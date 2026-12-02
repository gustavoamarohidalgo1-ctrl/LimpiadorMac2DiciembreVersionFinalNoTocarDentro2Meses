import AppKit
import Foundation

// Optimización sin pérdida de apps instaladas como root (/Applications: Microsoft Word ↔ PowerPoint, Zoom…),
// limpieza auditada de servicios huérfanos de /Library, escudos preventivos (Brave DiskCacheSize, Gradle init.d)
// y Guardián de meta de espacio libre (160 GB) con mantenimiento automático al cerrar apps.

// MARK: - Optimización APFS sin pérdida de apps de root (LZFSE Tipo 12 + Clones CoW entre suites)

enum OptimizadorAppsRoot {
    struct AppRoot: Identifiable, Sendable {
        var id: String { ruta }
        let ruta: String
        let nombre: String
        let bundleID: String
        let equipo: String?
        let abierta: Bool
    }

    struct Resumen: Sendable {
        let apps: [AppRoot]
        /// Ahorro estimado por deduplicación APFS CoW entre apps de la misma suite (p. ej. Word ↔ PowerPoint).
        let ahorroClonacion: Int64
        let archivosClonables: Int
        /// Ahorro estimado por compresión LZFSE Tipo 12 sobre los archivos que quedan únicos sin comprimir.
        let ahorroCompresion: Int64
        let archivosComprimibles: Int
        var ahorroTotal: Int64 { ahorroClonacion + ahorroCompresion }
        var appsAbiertas: [String] { apps.filter(\.abierta).map(\.nombre) }
    }

    struct ParClonable: Sendable {
        let fuente: String
        let copia: String
        let tamano: Int64
        let ocupaCopia: Int64
    }

    /// Apps en `/Applications` propiedad de `root`, que no son de Apple ni están protegidas por SIP (`SF_RESTRICTED`).
    static func candidatas(procesos: Procesos? = nil) -> [AppRoot] {
        guard !Rutas.casaDePrueba else { return [] }
        let p = procesos ?? Procesos.capturar()
        var r: [AppRoot] = []
        let base = URL(fileURLWithPath: "/Applications")
        for h in Rutas.hijos(base) where h.pathExtension.lowercased() == "app" {
            let real = Rutas.real(h)
            guard real.hasPrefix("/Applications/") else { continue }
            var st = stat()
            guard lstat(real, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == 0,
                  (st.st_flags & UInt32(SF_RESTRICTED)) == 0,
                  let info = NSDictionary(contentsOfFile: real + "/Contents/Info.plist"),
                  let id = (info["CFBundleIdentifier"] as? String)?.lowercased(),
                  !id.isEmpty,
                  !id.hasPrefix("com.apple.") else { continue }
            // Excluir apps cuya actualización haya ocurrido hace menos de 24 h (evita tocar updates a medias).
            var stPlist = stat()
            if lstat(real + "/Contents/Info.plist", &stPlist) == 0,
               Date().timeIntervalSince1970 - TimeInterval(stPlist.st_mtimespec.tv_sec) < 86400 {
                continue
            }
            let display = (info["CFBundleDisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let nombre = display ?? h.deletingPathExtension().lastPathComponent
            let equipo = FirmaDeCodigo.equipo(real)
            let abierta = p.appAbierta([id, nombre]) != nil
            r.append(AppRoot(ruta: real, nombre: nombre, bundleID: id, equipo: equipo, abierta: abierta))
        }
        return r.sorted { $0.nombre < $1.nombre }
    }

    /// Busca archivos idénticos (≥ 64 KiB) aún sin clonar entre apps de la misma suite (mismo Team ID, como Word y PowerPoint).
    /// Devuelve los pares (fuente en la primera app de la suite, copia a clonar en la segunda).
    static func paresClonables(en apps: [AppRoot]) -> [ParClonable] {
        var porEquipo: [String: [AppRoot]] = [:]
        for a in apps {
            guard let eq = a.equipo, !eq.isEmpty else { continue }
            porEquipo[eq, default: []].append(a)
        }
        var pares: [ParClonable] = []
        let fm = FileManager.default
        let minTam: Int64 = 65_536

        for (_, grupo) in porEquipo where grupo.count >= 2 {
            // Orden determinista: la app más grande primero como fuente (p. ej. Word antes que PowerPoint).
            let ordenadas = grupo.sorted { $0.nombre < $1.nombre }
            struct Entrada { let ruta: String; let tamano: Int64; let ocupa: Int64; let cid: UInt64; let inodo: UInt64; let dev: Int32 }
            var indiceFuente: [String: [Entrada]] = [:] // clave = "<relPath>:<size>"

            func indexar(_ app: AppRoot, esPrimera: Bool) {
                let prefijo = app.ruta + "/"
                guard let en = fm.enumerator(at: URL(fileURLWithPath: app.ruta),
                                             includingPropertiesForKeys: [.fileContentIdentifierKey]) else { return }
                for case let u as URL in en {
                    var st = stat()
                    guard lstat(u.path, &st) == 0,
                          (st.st_mode & S_IFMT) == S_IFREG,
                          st.st_nlink == 1,
                          Int64(st.st_size) >= minTam,
                          (st.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | SF_RESTRICTED | SF_DATALESS)) == 0 else { continue }
                    let rel = u.path.hasPrefix(prefijo) ? String(u.path.dropFirst(prefijo.count)) : u.lastPathComponent
                    // Nunca tocar archivos de recibo ni firma raíz (_CodeSignature / _MASReceipt / Info.plist).
                    if rel.hasPrefix("Contents/_CodeSignature/") || rel.hasPrefix("Contents/_MASReceipt/")
                        || rel == "Contents/Info.plist" || rel == "Contents/PkgInfo" { continue }
                    let v = try? u.resourceValues(forKeys: [.fileContentIdentifierKey])
                    let cid = (v?.allValues[.fileContentIdentifierKey] as? NSNumber)?.uint64Value ?? 0
                    let ocupa = Int64(st.st_blocks) * 512
                    guard ocupa >= 8192 else { continue }
                    let ent = Entrada(ruta: u.path, tamano: Int64(st.st_size), ocupa: ocupa, cid: cid, inodo: st.st_ino, dev: st.st_dev)
                    let clave = "\(rel):\(ent.tamano)"
                    if esPrimera {
                        indiceFuente[clave, default: []].append(ent)
                    } else if let cands = indiceFuente[clave] {
                        for f in cands {
                            guard f.dev == ent.dev, f.inodo != ent.inodo else { continue }
                            if f.cid != 0 && f.cid == ent.cid { continue } // ya son clones APFS
                            guard let hf = Huella.parcial(URL(fileURLWithPath: f.ruta), tamano: f.tamano),
                                  let hc = Huella.parcial(URL(fileURLWithPath: ent.ruta), tamano: ent.tamano),
                                  hf == hc else { continue }
                            pares.append(ParClonable(fuente: f.ruta, copia: ent.ruta, tamano: ent.tamano, ocupaCopia: ent.ocupa))
                            break
                        }
                    }
                }
            }

            if let primera = ordenadas.first {
                indexar(primera, esPrimera: true)
                for otra in ordenadas.dropFirst() { indexar(otra, esPrimera: false) }
            }
        }
        return pares
    }

    /// Escaneo 100 % de solo lectura para mostrar en «Liberar al máximo» cuánto espacio real se libera optimizando
    /// apps de root sin borrar nada (sin doble conteo entre clonación y compresión).
    static func escanear(procesos: Procesos? = nil) -> Resumen? {
        let apps = candidatas(procesos: procesos)
        guard !apps.isEmpty else { return nil }
        let pares = paresClonables(en: apps)
        let rutasClonadas = Set(pares.map(\.copia))
        let ahorroClon = pares.reduce(Int64(0)) { $0 + $1.ocupaCopia }

        let abiertos = ArchivosAbiertos()
        var ahorroComp: Int64 = 0
        var archivosComp = 0
        var appsUtiles: [AppRoot] = []
        let appsConClones = Set(pares.flatMap { par -> [String] in
            apps.filter { par.fuente.hasPrefix($0.ruta + "/") || par.copia.hasPrefix($0.ruta + "/") }.map(\.ruta)
        })

        for app in apps {
            let c = Compresion(raices: [app.ruta], minDias: 1, apps: true, ignorarCtime: true)
            let b = Compresor.buscar(c, abiertos: abiertos, estimar: true, excluir: rutasClonadas,
                                     ignorarAbiertos: true, paraRoot: true)
            let vale = b.ahorro >= 50_000_000 || appsConClones.contains(app.ruta)
            if vale {
                appsUtiles.append(app)
                ahorroComp += b.ahorro
                archivosComp += b.candidatos.count
            }
        }
        let total = ahorroClon + ahorroComp
        guard total >= 50_000_000, !appsUtiles.isEmpty else { return nil }
        return Resumen(apps: appsUtiles, ahorroClonacion: ahorroClon, archivosClonables: pares.count,
                       ahorroCompresion: ahorroComp, archivosComprimibles: archivosComp)
    }

    // MARK: - Ejecución auditada como root (--optimizar-apps-root)

    /// Ejecuta la optimización sin pérdida sobre las apps de root descubiertas en `/Applications` (nunca toma rutas de argv).
    /// Comprueba firma estricta antes y después de cada app; si fallara, revierte automáticamente.
    static func ejecutarComoRoot() -> Int32 {
        guard geteuid() == 0 else {
            fputs("ERROR: --optimizar-apps-root requiere privilegios de administrador.\n", stderr)
            return 1
        }
        let procesos = Procesos.capturar()
        let apps = candidatas(procesos: procesos)
        guard !apps.isEmpty else {
            print("OPTIMIZADO_ROOT_OK\t0\t0\t0\tninguna")
            return 0
        }

        // Carpeta temporal en el mismo volumen APFS que /Applications (/private/var/tmp está en Macintosh HD - Data).
        let tempBase = "/private/var/tmp/limpiadormac-root-\(UUID().uuidString)"
        guard mkdir(tempBase, 0o700) == 0 else {
            fputs("ERROR: no pude crear carpeta temporal en /private/var/tmp.\n", stderr)
            return 2
        }
        defer { try? FileManager.default.removeItem(atPath: tempBase) }

        var stApps = stat(); var stTmp = stat()
        guard lstat("/Applications", &stApps) == 0, lstat(tempBase, &stTmp) == 0, stApps.st_dev == stTmp.st_dev else {
            fputs("ERROR: /Applications y /private/var/tmp están en volúmenes distintos.\n", stderr)
            return 3
        }

        let cerradas = apps.filter { !$0.abierta }
        guard !cerradas.isEmpty else {
            let abiertas = apps.map(\.nombre).joined(separator: ", ")
            fputs("ABIERTAS: Cierra primero \(abiertas).\n", stderr)
            return 4
        }

        // Verificar firma válida ANTES de tocar ninguna app.
        var validas: [AppRoot] = []
        for app in cerradas {
            if FirmaDeCodigo.comprobar(app.ruta) == .valida {
                validas.append(app)
            }
        }
        guard !validas.isEmpty else {
            fputs("ERROR: ninguna app tenía firma válida antes de empezar.\n", stderr)
            return 5
        }

        var ahorroTotal: Int64 = 0
        var totalComprimidos = 0
        var totalClonados = 0
        var appsTocadas: [String] = []
        var archivosComprimidosPorApp: [String: [String]] = [:]

        // Paso 1: Comprimir en LZFSE Tipo 12 las apps elegibles (excluyendo las copias que luego se clonarán de otra app).
        let pares = paresClonables(en: validas)
        let rutasQueSeClonaran = Set(pares.map(\.copia))

        for app in validas {
            // Si la app tiene candidatos (o será fuente de clones), comprimirla primero para que los clones hereden LZFSE.
            let c = Compresion(raices: [app.ruta], minDias: 1, apps: true, ignorarCtime: true)
            let abiertos = ArchivosAbiertos.ahora()
            guard abiertos.leidos else { continue }
            let busq = Compresor.buscar(c, abiertos: abiertos, estimar: true, excluir: rutasQueSeClonaran,
                                        ignorarAbiertos: false, paraRoot: true)
            guard busq.ahorro >= 10_000_000 else { continue }
            let res = Compresor.comprimirComoRoot(raiz: app.ruta, temporalBase: tempBase, excluir: rutasQueSeClonaran, enUso: {
                Procesos.capturar().appAbierta([app.bundleID, app.nombre])
            })
            if res.comprimidos > 0 {
                if FirmaDeCodigo.comprobar(app.ruta) == .valida {
                    ahorroTotal += res.ahorro
                    totalComprimidos += res.comprimidos
                    archivosComprimidosPorApp[app.ruta] = res.archivos
                    if !appsTocadas.contains(app.nombre) { appsTocadas.append(app.nombre) }
                } else {
                    // Rollback inmediato si la firma fallara.
                    _ = Compresor.descomprimirComoRoot(res.archivos, raiz: app.ruta, temporalBase: tempBase)
                    fputs("AVISO: firma no validó en \(app.nombre) tras comprimir; revertida.\n", stderr)
                }
            }
        }

        // Paso 2: Clonar (CoW) archivos idénticos entre apps de la misma suite (heredando compresión LZFSE de la fuente).
        if !pares.isEmpty {
            let abiertos = ArchivosAbiertos.ahora()
            if abiertos.leidos {
                var respaldosPorApp: [String: [(original: String, respaldo: String, estado: Compresor.EstadoArchivo)]] = [:]
                for (idx, par) in pares.enumerated() {
                    guard let stF = Compresor.EstadoArchivo(ruta: par.fuente), stF.esRegular,
                          let stC = Compresor.EstadoArchivo(ruta: par.copia), stC.esRegular,
                          stF.tamano == stC.tamano, stF.dispositivo == stC.dispositivo, stF.inodo != stC.inodo,
                          stC.enlaces == 1,
                          abiertos.hayAbierto(rutaReal: Rutas.real(URL(fileURLWithPath: par.copia))) == nil else { continue }
                    let tmpClon = "\(tempBase)/clon-\(idx)"
                    guard clonefile(par.fuente, tmpClon, UInt32(CLONE_NOFOLLOW)) == 0 else { continue }
                    guard Compresor.mismoContenido(par.copia, tmpClon, tamano: stC.tamano) else {
                        unlink(tmpClon)
                        continue
                    }
                    // Igualar dueño, grupo, permisos, xattrs, ACL y fechas al original de destino.
                    _ = lchown(tmpClon, stC.dueno, stC.grupo)
                    chmod(tmpClon, 0o600)
                    guard Compresor.igualarACL(de: par.copia, en: tmpClon),
                          Compresor.igualarAtributos(de: par.copia, en: tmpClon) else {
                        unlink(tmpClon)
                        continue
                    }
                    chmod(tmpClon, stC.modo & 0o7777)
                    _ = Compresor.ponerFechas(tmpClon, stC)
                    // Intercambio atómico: el original queda en tmpClon hasta validar firma.
                    guard renamex_np(tmpClon, par.copia, UInt32(RENAME_SWAP)) == 0 else {
                        unlink(tmpClon)
                        continue
                    }
                    if let appDestino = validas.first(where: { par.copia.hasPrefix($0.ruta + "/") }) {
                        respaldosPorApp[appDestino.ruta, default: []].append((par.copia, tmpClon, stC))
                    } else {
                        unlink(tmpClon)
                    }
                }
                // Validar firma de cada app destino antes de borrar los originales en tmpBase.
                for (rutaApp, lista) in respaldosPorApp {
                    if FirmaDeCodigo.comprobar(rutaApp) == .valida {
                        for item in lista {
                            unlink(item.respaldo)
                            ahorroTotal += item.estado.ocupa
                            totalClonados += 1
                        }
                        if let nombre = validas.first(where: { $0.ruta == rutaApp })?.nombre, !appsTocadas.contains(nombre) {
                            appsTocadas.append(nombre)
                        }
                    } else {
                        // Rollback atómico completo de la app si fallara la firma.
                        for item in lista {
                            _ = renamex_np(item.respaldo, item.original, UInt32(RENAME_SWAP))
                            unlink(item.respaldo)
                        }
                        fputs("AVISO: firma no validó en \(rutaApp) tras clonar; revertida.\n", stderr)
                    }
                }
            }
        }

        let listaApps = appsTocadas.isEmpty ? "ninguna" : appsTocadas.joined(separator: ", ")
        print("OPTIMIZADO_ROOT_OK\t\(ahorroTotal)\t\(totalComprimidos)\t\(totalClonados)\t\(listaApps)")
        return 0
    }

    /// Invoca `--optimizar-apps-root` sobre el propio ejecutable de LimpiadorMac mediante diálogo nativo de contraseña/Touch ID.
    static func optimizarConContrasena(appsNombres: [String]) -> (ok: Bool, liberado: Int64, detalle: String) {
        guard let ejecutable = Bundle.main.executablePath,
              FileManager.default.isExecutableFile(atPath: ejecutable) else {
            return (false, 0, "No encontré el ejecutable de LimpiadorMac para ejecutar la optimización.")
        }
        let cmd = "\(DatosDelSistema.comillas(ejecutable)) --optimizar-apps-root"
        let escapado = cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let lista = appsNombres.isEmpty ? "apps instaladas" : Formato.lista(appsNombres)
        let prompt = "LimpiadorMac necesita tu contraseña de administrador para comprimir y deduplicar sin borrar nada: \(lista)."
            .replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let guion = "do shell script \"\(escapado)\" with prompt \"\(prompt)\" with administrator privileges"
        let antes = InfoDisco.libreAhora()
        let r = Shell.comando("/usr/bin/osascript", ["-e", guion], limite: 900)
        guard r.estado == 0 else {
            let low = r.salida.lowercased()
            if low.contains("user canceled") || r.salida.contains("-128") {
                return (false, 0, "Cancelaste la contraseña de administrador: no se tocó nada.")
            }
            if r.salida.contains("ABIERTAS:") {
                let linea = r.salida.split(separator: "\n").first { $0.contains("ABIERTAS:") }.map(String.init) ?? "Cierra las apps antes de optimizarlas."
                return (false, 0, linea.replacingOccurrences(of: "ABIERTAS: ", with: ""))
            }
            return (false, 0, "No se pudo completar la optimización (código \(r.estado)).")
        }
        let despues = Medidor.estabilizar()
        let medido = max(0, despues - antes)
        // Parsear resumen estructurado del subproceso si existe.
        var comp = 0, clon = 0, reportado: Int64 = 0
        var appsHechas = lista
        if let linea = r.salida.split(separator: "\n").last(where: { $0.hasPrefix("OPTIMIZADO_ROOT_OK\t") }) {
            let p = linea.split(separator: "\t").map(String.init)
            if p.count >= 5 {
                reportado = Int64(p[1]) ?? 0
                comp = Int(p[2]) ?? 0
                clon = Int(p[3]) ?? 0
                appsHechas = p[4]
            }
        }
        let liberado = max(medido, reportado)
        Historial.registrar(["apps root optimizadas\t\(liberado)\t\(appsHechas) (comprimidos \(comp), clonados \(clon))"])
        return (true, liberado, "Optimización sin pérdida completada (\(appsHechas)): \(Formato.numero(comp)) comprimidos en LZFSE y \(Formato.numero(clon)) clones APFS. Ahorro real: \(Formato.bytes(liberado)).")
    }

    // MARK: - Limpieza auditada de servicios huérfanos en /Library (--limpiar-servicios-huerfanos)

    /// Re-escanea como root `DatosDelSistema.servicios(...)` y elimina únicamente LaunchDaemons/LaunchAgents/Helpers
    /// cuya app dueña ya no existe, validando estrictamente cada ruta sin aceptar argumentos arbitrarios.
    static func limpiarServiciosHuerfanosComoRoot() -> Int32 {
        guard geteuid() == 0 else {
            fputs("ERROR: requiere privilegios de administrador.\n", stderr)
            return 1
        }
        let apps = AppsInstaladas.cargar()
        let procesos = Procesos.capturar()
        let restos = DatosDelSistema.servicios(apps: apps, programas: Set(procesos.programas.map(\.ruta)))
        var quitados = 0
        var liberado: Int64 = 0
        for resto in restos {
            let plist = resto.id
            guard plist.hasPrefix("/Library/LaunchDaemons/") || plist.hasPrefix("/Library/LaunchAgents/"),
                  plist.hasSuffix(".plist"), !plist.contains("/../") else { continue }
            var st = stat()
            guard lstat(plist, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
                  let d = NSDictionary(contentsOfFile: plist) as? [String: Any],
                  let etiqueta = d["Label"] as? String, !etiqueta.lowercased().hasPrefix("com.apple.") else { continue }
            let esDaemon = plist.hasPrefix("/Library/LaunchDaemons/")
            if esDaemon {
                _ = Shell.comando("/bin/launchctl", ["bootout", "system/" + etiqueta], limite: 10)
            } else if let uidStr = Shell.ejecutar("/usr/bin/stat", ["-f", "%u", "/dev/console"], limite: 5).salida.trimmingCharacters(in: .whitespacesAndNewlines) as String?,
                      !uidStr.isEmpty, uidStr != "0" {
                _ = Shell.comando("/bin/launchctl", ["bootout", "gui/\(uidStr)/" + etiqueta], limite: 10)
            }
            if let programa = (d["Program"] as? String) ?? (d["ProgramArguments"] as? [String])?.first,
               programa.hasPrefix("/Library/PrivilegedHelperTools/"), !programa.contains("/../") {
                let realProg = Rutas.real(URL(fileURLWithPath: programa))
                if Rutas.padre(realProg) == Rutas.real(URL(fileURLWithPath: "/Library/PrivilegedHelperTools")) {
                    var stP = stat()
                    if lstat(realProg, &stP) == 0, (stP.st_mode & S_IFMT) == S_IFREG {
                        liberado += Int64(stP.st_blocks) * 512
                        unlink(realProg)
                    }
                }
            }
            if unlink(plist) == 0 {
                liberado += Int64(st.st_blocks) * 512
                quitados += 1
            }
        }
        print("SERVICIOS_LIMPIADOS_OK\t\(quitados)\t\(liberado)")
        return 0
    }

    static func limpiarServiciosHuerfanosConContrasena(cuantos: Int) -> (ok: Bool, liberado: Int64, detalle: String) {
        guard let ejecutable = Bundle.main.executablePath,
              FileManager.default.isExecutableFile(atPath: ejecutable) else {
            return (false, 0, "No encontré el ejecutable de LimpiadorMac.")
        }
        let cmd = "\(DatosDelSistema.comillas(ejecutable)) --limpiar-servicios-huerfanos"
        let escapado = cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let prompt = "LimpiadorMac necesita tu contraseña de administrador para quitar \(cuantos) servicios de apps que ya desinstalaste."
        let guion = "do shell script \"\(escapado)\" with prompt \"\(prompt)\" with administrator privileges"
        let r = Shell.comando("/usr/bin/osascript", ["-e", guion], limite: 60)
        guard r.estado == 0 else {
            let low = r.salida.lowercased()
            return (false, 0, low.contains("user canceled") || r.salida.contains("-128")
                ? "Cancelaste la contraseña de administrador: no se borró nada."
                : "No se pudieron limpiar los servicios huérfanos (código \(r.estado)).")
        }
        var quitados = cuantos
        var liberado: Int64 = 0
        if let linea = r.salida.split(separator: "\n").last(where: { $0.hasPrefix("SERVICIOS_LIMPIADOS_OK\t") }) {
            let p = linea.split(separator: "\t").map(String.init)
            if p.count >= 3 {
                quitados = Int(p[1]) ?? cuantos
                liberado = Int64(p[2]) ?? 0
            }
        }
        Historial.registrar(["servicios huérfanos quitados\t\(liberado)\t\(quitados) servicios"])
        return (true, liberado, "Quitados \(quitados) servicios huérfanos (\(Formato.bytes(liberado)) liberados y menos ruido en los registros de macOS).")
    }
}

// MARK: - Escudos Preventivos para Mantener ≥ 160 GB Libres

enum EscudosPreventivos {
    /// Tope de caché en disco de Brave Browser (política nativa Chromium `DiskCacheSize`): 256 MiB en vez de 1.6+ GB.
    static let topeCacheBraveBytes = 268_435_456
    private static let dominioBrave = "com.brave.Browser"
    private static let claveBrave = "DiskCacheSize"

    static var braveInstalado: Bool {
        FileManager.default.fileExists(atPath: "/Applications/Brave Browser.app")
            || FileManager.default.fileExists(atPath: Rutas.enHome("Library/Application Support/BraveSoftware").path)
    }

    static var escudoBraveActivo: Bool {
        let r = Shell.ejecutar("/usr/bin/defaults", ["read", dominioBrave, claveBrave], limite: 4)
        guard r.estado == 0, let n = Int(r.salida.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return n > 0 && n <= topeCacheBraveBytes
    }

    @discardableResult
    static func activarEscudoBrave(_ activar: Bool) -> Bool {
        let args = activar
            ? ["write", dominioBrave, claveBrave, "-integer", "\(topeCacheBraveBytes)"]
            : ["delete", dominioBrave, claveBrave]
        let r = Shell.ejecutar("/usr/bin/defaults", args, limite: 5)
        return r.estado == 0 || !activar
    }

    /// Script de retención automática para Gradle 8.11+ (`~/.gradle/init.d/limpiadormac-cache.init.gradle`).
    static func rutaScriptGradle(en home: URL = Rutas.home) -> URL {
        home.appendingPathComponent(".gradle/init.d/limpiadormac-cache.init.gradle")
    }

    static var gradleInstalado: Bool {
        FileManager.default.fileExists(atPath: Rutas.enHome(".gradle").path)
    }

    static func escudoGradleActivo(en home: URL = Rutas.home) -> Bool {
        FileManager.default.fileExists(atPath: rutaScriptGradle(en: home).path)
    }

    static let contenidoScriptGradle = """
    // Generado por LimpiadorMac (totalmente reversible desde «Liberar al máximo»).
    // Mantiene acotadas automáticamente las cachés de Gradle 8.11+ para conservar espacio libre.
    beforeSettings { settings ->
        settings.caches {
            releasedWrappers.removeUnusedEntriesAfterDays = 14
            snapshotWrappers.removeUnusedEntriesAfterDays = 7
            downloadedResources.removeUnusedEntriesAfterDays = 14
            createdResources.removeUnusedEntriesAfterDays = 7
            buildCache.removeUnusedEntriesAfterDays = 7
            daemonLogs.removeUnusedEntriesAfterDays = 7
        }
    }
    """

    @discardableResult
    static func activarEscudoGradle(_ activar: Bool, en home: URL = Rutas.home) -> Bool {
        let url = rutaScriptGradle(en: home)
        if activar {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(contenidoScriptGradle.utf8).write(to: url, options: .atomic)
                return true
            } catch {
                return false
            }
        } else {
            try? FileManager.default.removeItem(at: url)
            return true
        }
    }
}

// MARK: - Guardián de Meta (160 GB) + Observador «Al Cerrar App»

@MainActor
final class GuardianDisco: ObservableObject {
    static let compartido = GuardianDisco()

    private static let claveMeta = "guardianMetaGB"
    private static let claveAutoCerrar = "guardianAutoAlCerrarApps"

    @Published var metaGB: Int {
        didSet { UserDefaults.standard.set(metaGB, forKey: Self.claveMeta) }
    }
    @Published var autoAlCerrarApps: Bool {
        didSet {
            UserDefaults.standard.set(autoAlCerrarApps, forKey: Self.claveAutoCerrar)
            actualizarObservador()
        }
    }
    @Published private(set) var libreActual: Int64 = InfoDisco.libreAhora()
    @Published private(set) var ultimoEvento: String?
    @Published private(set) var trabajando = false

    private var observadorCierre: NSObjectProtocol?
    private var temporizador: Timer?

    /// Apps vigiladas por el Guardián al cerrarse: cuando el usuario las cierra, limpia su caché segura si supera
    /// el umbral y vuelve a comprimir la app en LZFSE si una actualización la descomprimió.
    private static let vigiladas: [String: (nombre: String, app: String, caches: [String], umbralBytes: Int64)] = [
        "com.brave.browser": ("Brave Browser", "/Applications/Brave Browser.app",
                              ["Library/Caches/BraveSoftware"], 250_000_000),
        "com.google.antigravity": ("Antigravity", "/Applications/Antigravity.app",
                                   ["Library/Caches/com.google.antigravity"], 200_000_000),
        "com.openai.codex": ("ChatGPT", "/Applications/ChatGPT.app",
                             ["Library/Caches/Codex"], 100_000_000),
        "com.openai.chat": ("ChatGPT", "/Applications/ChatGPT.app",
                            ["Library/Caches/com.openai.chat"], 100_000_000),
        "com.google.android.studio": ("Android Studio", "/Applications/Android Studio.app",
                                      [], 0),
    ]

    private init() {
        let g = UserDefaults.standard.integer(forKey: Self.claveMeta)
        self.metaGB = g >= 20 ? g : 160
        self.autoAlCerrarApps = UserDefaults.standard.bool(forKey: Self.claveAutoCerrar)
        actualizarObservador()
        iniciarMonitor()
    }

    var metaBytes: Int64 { Int64(metaGB) * 1_000_000_000 }
    var cumpleMeta: Bool { libreActual >= metaBytes }
    var faltanParaMeta: Int64 { max(0, metaBytes - libreActual) }

    func refrescarDisco() {
        libreActual = InfoDisco.libreAhora()
    }

    private func iniciarMonitor() {
        temporizador?.invalidate()
        temporizador = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refrescarDisco() }
        }
    }

    private func actualizarObservador() {
        if let o = observadorCierre {
            NSWorkspace.shared.notificationCenter.removeObserver(o)
            observadorCierre = nil
        }
        guard autoAlCerrarApps else { return }
        observadorCierre = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] nota in
            guard let app = nota.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let id = app.bundleIdentifier?.lowercased() else { return }
            Task { @MainActor in self?.alCerrarApp(bundleID: id) }
        }
    }

    private func alCerrarApp(bundleID: String) {
        guard autoAlCerrarApps, !trabajando, let cfg = Self.vigiladas[bundleID] else { return }
        guard Almacen.actual?.limpiando != true, Almacen.actual?.analizando != true else { return }
        trabajando = true
        Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            let procesos = Procesos.capturar()
            guard procesos.fiable, procesos.appAbierta([bundleID, cfg.nombre]) == nil else {
                await MainActor.run { self.trabajando = false }
                return
            }
            var ahorrado: Int64 = 0
            // 1. Limpiar caché segura si supera el umbral configurado.
            for rel in cfg.caches {
                let u = Rutas.enHome(rel)
                guard Rutas.existe(u), Seguridad.sePuedeBorrar(u),
                      procesos.abiertos.hayAbierto(dentroDe: u.path) == nil else { continue }
                let tam = Tamanos.recorriendo(u.path)
                if tam >= cfg.umbralBytes {
                    if (try? FileManager.default.removeItem(at: u)) != nil {
                        ahorrado += tam
                    }
                }
            }
            // 2. Si la app propia se actualizó y tiene >= 80 MB ahorrables en LZFSE, re-comprimirla con validación de firma.
            if Seguridad.appPropia(cfg.app) == cfg.app,
               FirmaDeCodigo.comprobar(cfg.app) == .valida {
                let c = Compresion(raices: [cfg.app], minDias: 0.01, apps: true, ignorarCtime: true)
                let busq = Compresor.buscar(c, abiertos: procesos.abiertos)
                if busq.ahorro >= 80_000_000 {
                    let res = Compresor.comprimir(c, enUso: { Procesos.capturar().appAbierta([bundleID, cfg.nombre]) })
                    if res.comprimidos > 0 {
                        if FirmaDeCodigo.comprobar(cfg.app) == .valida {
                            ahorrado += res.ahorro
                            AppsComprimidas.apuntar(app: cfg.app, nombre: cfg.nombre, identificador: bundleID,
                                                    version: AppsPropias.version(de: cfg.app), archivos: res.archivos)
                        } else {
                            _ = Compresor.descomprimir(res.archivos, raiz: cfg.app, apps: true)
                        }
                    }
                }
            }
            let ahorradoFinal = ahorrado
            if ahorradoFinal > 0 {
                Historial.registrar(["guardián al cerrar \(cfg.nombre)\t\(ahorradoFinal)\tautomático"])
            }
            let nuevoLibre = InfoDisco.libreAhora()
            await MainActor.run {
                self.libreActual = nuevoLibre
                self.trabajando = false
                if ahorradoFinal > 0 {
                    self.ultimoEvento = "Al cerrar \(cfg.nombre): +\(Formato.bytes(ahorradoFinal)) recuperados"
                    Almacen.actual?.refrescarTrasAccionExterna()
                }
            }
        }
    }
}
