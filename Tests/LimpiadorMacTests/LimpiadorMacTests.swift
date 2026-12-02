import AppKit
import Darwin
import Foundation
import SQLite3
import SwiftUI
import XCTest
@testable import LimpiadorMac

final class LimpiadorMacTests: XCTestCase {
    private var tmpDir: URL!

    override func setUpWithError() throws {
        Historial.registroActivo = false
        let base = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("limpiadormac-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tmpDir = base
    }

    override func tearDownWithError() throws {
        Historial.registroActivo = true
        if let tmpDir {
            try? FileManager.default.removeItem(at: tmpDir)
        }
    }

    // MARK: - Huella (SHA-256 & parcial)

    func testHuellaSha256YParcial() throws {
        let vacio = tmpDir.appendingPathComponent("vacio.bin")
        try Data().write(to: vacio)
        XCTAssertEqual(Huella.sha256(vacio), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(Huella.parcial(vacio, tamano: 0), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")

        let a = tmpDir.appendingPathComponent("a.bin")
        let b = tmpDir.appendingPathComponent("b.bin")
        let c = tmpDir.appendingPathComponent("c.bin")
        // Archivo > 4 MB para probar múltiples lecturas de bloque y salida limpia en EOF.
        let grande = Data(repeating: 0x5A, count: 4_500_000)
        var distinto = grande
        distinto[2_000_000] = 0x5B
        try grande.write(to: a)
        try grande.write(to: b)
        try distinto.write(to: c)

        let ha = Huella.sha256(a)
        let hb = Huella.sha256(b)
        let hc = Huella.sha256(c)
        XCTAssertNotNil(ha)
        XCTAssertEqual(ha, hb)
        XCTAssertNotEqual(ha, hc)

        XCTAssertEqual(Huella.parcial(a, tamano: Int64(grande.count)), Huella.parcial(b, tamano: Int64(grande.count)))
    }

    // MARK: - Seguridad (protección recursiva y Homebrew)

    func testSeguridadRutasProtegidas() throws {
        let home = Rutas.home.path
        // Correo protegido salvo RemoteContentURLCache
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Library/Mail/V10/INBOX.mbox/msg.emlx")))
        XCTAssertTrue(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Library/Mail/V10/MailData/RemoteContentURLCache/img.png")))

        // Mensajes, iCloud, CloudStorage, Fotos y Cuentas protegidos recursivamente
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Library/Messages/chat.db")))
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Library/Mobile Documents/com~apple~CloudDocs/doc.pdf")))
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Library/CloudStorage/OneDrive/doc.pdf")))
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Library/Photos/Libraries/x.db")))
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Library/Accounts/Accounts4.sqlite")))
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Pictures/Photos Library.photoslibrary/database/Photos.sqlite")))

        // Carpetas de llaves y git en cualquier profundidad (incluso como sufijo exacto)
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Respaldos/.ssh")))
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Respaldos/.gnupg")))
        XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Proyecto/.git")))

        // Secretos y keystores sueltos
        for secreto in ["release.jks", "app.keystore", "cert.p12", "key.pfx", "AuthKey.p8", "vault.kdbx", "id_rsa", "id_ed25519", ".netrc", ".env", ".env.production"] {
            XCTAssertFalse(Seguridad.sePuedeBorrar(URL(fileURLWithPath: home + "/Downloads/\(secreto)")), "Debió bloquear \(secreto)")
        }

        // Temporal propio en /private/tmp sí se puede borrar
        let seguro = tmpDir.appendingPathComponent("cache.tmp")
        try Data("ok".utf8).write(to: seguro)
        XCTAssertTrue(Seguridad.sePuedeBorrar(seguro))

        // sePuedeModificar rechaza /System/Library
        XCTAssertFalse(Seguridad.sePuedeModificar(URL(fileURLWithPath: "/System/Library/CoreServices")))
        // Si /opt/homebrew/Cellar existe y pertenece al usuario actual, debe permitirse modificar (compresión APFS)
        var st = stat()
        if lstat("/opt/homebrew/Cellar", &st) == 0 && st.st_uid == getuid() {
            XCTAssertTrue(Seguridad.sePuedeModificar(URL(fileURLWithPath: "/opt/homebrew/Cellar")))
        }
    }

    // MARK: - Enlaces simbólicos rotos en Limpiador

    func testBorradoDeEnlaceRoto() throws {
        let enlace = tmpDir.appendingPathComponent("comando-roto")
        try FileManager.default.createSymbolicLink(atPath: enlace.path, withDestinationPath: tmpDir.path + "/no-existe-jamas")
        var st = stat()
        XCTAssertEqual(lstat(enlace.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFLNK)
        XCTAssertTrue(Seguridad.sePuedeBorrar(enlace))

        let el = Elemento(
            nombre: "Enlace roto de prueba",
            detalle: "Enlace de prueba",
            consecuencia: "Ninguna",
            rutas: [enlace],
            categoria: .desarrollo,
            riesgo: .seguro,
            seleccionado: true
        )
        let res = Limpiador.limpiar([el], modo: .definitivo, progreso: { _, _ in }, capturar: {
            var p = Procesos()
            p.fiable = true
            return p
        })
        XCTAssertEqual(res.elementosLimpiados, 1)
        XCTAssertTrue(res.errores.isEmpty, "Errores inesperados: \(res.errores)")
        XCTAssertNotEqual(lstat(enlace.path, &st), 0, "El enlace roto debió haberse borrado")
    }

    // MARK: - SQLite: integra y vacuumSinRiesgo

    private func crearSQLite(_ nombre: String, sql: String) throws -> String {
        let ruta = tmpDir.appendingPathComponent(nombre).path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(ruta, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        if let err {
            let msg = String(cString: err)
            sqlite3_free(err)
            XCTFail("Error creando SQLite \(nombre): \(msg)")
        }
        XCTAssertEqual(rc, SQLITE_OK)
        return ruta
    }

    func testRespaldoDeBaseIntegraRechazaArchivoVacio() throws {
        let vacia = tmpDir.appendingPathComponent("truncada.sqlite").path
        try Data().write(to: URL(fileURLWithPath: vacia))
        XCTAssertFalse(RespaldoDeBase.integra(vacia), "Una base truncada a 0 bytes nunca debe pasar integrity_check")

        let valida = try crearSQLite("valida.sqlite", sql: "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT); INSERT INTO t VALUES (1, 'hola');")
        XCTAssertTrue(RespaldoDeBase.integra(valida))
    }

    func testVacuumSinRiesgo() throws {
        let segura = try crearSQLite("segura.sqlite", sql: """
            CREATE TABLE a (id INTEGER PRIMARY KEY, x TEXT);
            CREATE TABLE b (id TEXT PRIMARY KEY, y TEXT);
            CREATE TABLE c (k1 TEXT, k2 INTEGER, PRIMARY KEY (k1, k2));
            CREATE TABLE d (id TEXT PRIMARY KEY, v BLOB) WITHOUT ROWID;
        """)
        XCTAssertTrue(Escaner.vacuumSinRiesgo(segura))

        // Tabla sin PRIMARY KEY pero con índice secundario: debe rechazarse.
        let sinPKConIndice = try crearSQLite("sin_pk.sqlite", sql: """
            CREATE TABLE eventos (msg TEXT, ts INTEGER);
            CREATE INDEX idx_ts ON eventos(ts);
        """)
        XCTAssertFalse(Escaner.vacuumSinRiesgo(sinPKConIndice))

        // Tabla virtual FTS5: debe rechazarse.
        let conFTS = try crearSQLite("con_fts.sqlite", sql: """
            CREATE TABLE docs (id INTEGER PRIMARY KEY, body TEXT);
            CREATE VIRTUAL TABLE docs_fts USING fts5(body);
        """)
        XCTAssertFalse(Escaner.vacuumSinRiesgo(conFTS))

        // Trigger que referencia rowid: debe rechazarse.
        let conTriggerRowid = try crearSQLite("con_trigger.sqlite", sql: """
            CREATE TABLE items (id TEXT PRIMARY KEY, body TEXT);
            CREATE TABLE audit (id INTEGER PRIMARY KEY, ref INTEGER);
            CREATE TRIGGER trg_items AFTER INSERT ON items BEGIN
                INSERT INTO audit(ref) VALUES (NEW.rowid);
            END;
        """)
        XCTAssertFalse(Escaner.vacuumSinRiesgo(conTriggerRowid))

        // PRIMARY KEY DESC: debe rechazarse.
        let conPKDesc = try crearSQLite("pk_desc.sqlite", sql: """
            CREATE TABLE desc_tbl (id INTEGER PRIMARY KEY DESC, v TEXT);
        """)
        XCTAssertFalse(Escaner.vacuumSinRiesgo(conPKDesc))
    }

    // MARK: - Nube (iCloud) mtime + contentAccessDate

    func testNubeNoSePuedeVerificaModificado() {
        let ahora = Date()
        let viejo = ahora.addingTimeInterval(-120 * 86400)
        let reciente = ahora.addingTimeInterval(-2 * 86400)
        let estado = Nube.Estado(
            enICloud: true, soloAqui: false, alDia: true, subido: true,
            subiendo: false, bajando: false, conflictos: false, abierto: viejo
        )
        XCTAssertNil(Nube.noSePuede(estado, ahora: ahora, minDias: 90, modificado: viejo))
        XCTAssertEqual(Nube.noSePuede(estado, ahora: ahora, minDias: 90, modificado: reciente), .reciente)
    }

    // MARK: - Xcode .xip y SemVer del SDK de Android

    func testVersionDeXipYCompararVersion() throws {
        let parsed = Escaner.versionDeXip("Xcode-16.2.0+16C5032a.xip")
        XCTAssertEqual(parsed?.version, "16.2")
        XCTAssertEqual(parsed?.compilacion, "16c5032a")
        XCTAssertEqual(parsed?.previa, false)

        let beta = Escaner.versionDeXip("Xcode_16.3_beta_2.xip")
        XCTAssertEqual(beta?.version, "16.3")
        XCTAssertNil(beta?.compilacion)
        XCTAssertEqual(beta?.previa, true)

        XCTAssertTrue(Escaner.compararVersion("35.0.0-rc4", "35.0.0"))
        XCTAssertFalse(Escaner.compararVersion("35.0.0", "35.0.0-rc4"))
        XCTAssertTrue(Escaner.compararVersion("34.0.0", "35.0.0-rc4"))

        // versionesDelSDK ignora subcarpetas alfabéticas (como "backup") y ordena SemVer
        let sdkTools = tmpDir.appendingPathComponent("build-tools")
        for sub in ["backup", "35.0.0", "35.0.0-rc4", "34.0.0"] {
            try FileManager.default.createDirectory(at: sdkTools.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        let sdk = Escaner.versionesDelSDK(sdkTools)
        XCTAssertEqual(sdk.versiones.map(\.lastPathComponent), ["34.0.0", "35.0.0-rc4", "35.0.0"])
    }

    // MARK: - Shell.comando conserva el final de la salida > 1 MB

    func testShellComandoConservaCola() {
        let res = Shell.comando("/usr/bin/awk", ["BEGIN { s=\"\"; for(i=0;i<1000;i++) s=s \"AAAAAAAAAA\"; for(j=0;j<120;j++) printf \"%s\", s; print \"MARCADOR_FINAL\" }"], limite: 10)
        XCTAssertEqual(res.estado, 0)
        XCTAssertFalse(res.agotado)
        XCTAssertTrue(res.salida.hasSuffix("MARCADOR_FINAL\n"), "La cola de salida (>1 MB) debe conservarse")
        XCTAssertLessThanOrEqual(res.salida.utf8.count, 1_000_000, "Shell.comando debe acotar la salida al último 1 MB")
    }

    func testLimpiezaTerminalCombinada() {
        var informe = DatosDelSistema.Informe()
        XCTAssertNil(informe.limpiezaTerminal)
        // Por debajo de 500 MB no dispara registros todavía.
        informe.registros = DatosDelSistema.Registros(bytes: 400_000_000)
        XCTAssertNil(informe.limpiezaTerminal)
        // A partir de 500 MB sí entra en limpiezaTerminal.
        informe.registros = DatosDelSistema.Registros(bytes: 600_000_000)
        XCTAssertEqual(informe.limpiezaTerminal?.acciones, [.registros])
        XCTAssertEqual(informe.limpiezaTerminal?.bytes, 600_000_000)

        informe.registros = DatosDelSistema.Registros(bytes: 2_300_000_000)
        informe.restos = [
            DatosDelSistema.Resto(id: "clt", titulo: "CLT", detalle: "", bytes: 1_400_000_000,
                                  comando: "sudo rm -rf /Library/Developer/CommandLineTools", accion: .commandLineTools),
            DatosDelSistema.Resto(id: "ddi", titulo: "DDI", detalle: "", bytes: 270_000_000,
                                  comando: "sudo rm -rf /Library/Developer/DeveloperDiskImages", accion: .imagenesDDI),
            // CoreCapture sin accion no debe inflar bytes ni partes.
            DatosDelSistema.Resto(id: "/Library/Logs/CrashReporter/CoreCapture/Bluetooth", titulo: "BT", detalle: "", bytes: 90_000_000,
                                  comando: "sudo rm -rf /Library/Logs/CrashReporter/CoreCapture/Bluetooth/*", accion: nil),
            DatosDelSistema.Resto(id: "/System/Library/Caches/com.apple.coresymbolicationd", titulo: "Símbolos",
                                  detalle: "", bytes: nil, comando: "sudo rm -rf ...", accion: .simbolosSistema),
        ]
        let term = informe.limpiezaTerminal
        XCTAssertNotNil(term)
        XCTAssertEqual(term?.bytes, 3_970_000_000)
        XCTAssertEqual(term?.partes.count, 3)
        XCTAssertEqual(term?.acciones, [.registros, .commandLineTools, .imagenesDDI])
        XCTAssertEqual(informe.accionesRootExtras, [.simbolosSistema])
        for acc in DatosDelSistema.AccionSistema.allCases {
            XCTAssertFalse(acc.comandoFijo.isEmpty)
            XCTAssertFalse(acc.titulo.isEmpty)
        }
    }

    // MARK: - Compresor nativo LZFSE Tipo 12 (compresión + descompresión + banderas + seguridad)

    func testCompresorNativoLZFSEComprimeYDescomprime() throws {
        // Creamos una carpeta temporal aislada dentro de ~/Library/Caches (permitida por Seguridad.sePuedeModificar) y la borramos al terminar.
        let raiz = Rutas.enHome("Library/Caches/com.gustavo.limpiadormac.lzfse-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: raiz, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: raiz) }

        // Simulamos un archivo JSONL grande con texto repetitivo y bloques Base64 (como sesiones de Codex/Antigravity).
        let base64 = Data(repeating: 0x41, count: 1024).base64EncodedString()
        var contenido = Data()
        for i in 0..<400 {
            let linea = "{\"idx\":\(i),\"role\":\"assistant\",\"payload\":\"\(base64)\",\"ok\":true}\n"
            contenido.append(contentsOf: linea.utf8)
        }
        let archivo = raiz.appendingPathComponent("sesion.jsonl")
        try contenido.write(to: archivo)

        // También un archivo con bandera UF_HIDDEN para verificar que las banderas extra se preservan intactas.
        let oculto = raiz.appendingPathComponent(".oculto.log")
        try contenido.write(to: oculto)
        XCTAssertEqual(chflags(oculto.path, UInt32(UF_HIDDEN)), 0)

        // Envejecemos ambos archivos 3 días para cumplir minDias: 1.
        let hace3Dias = time_t(Date().timeIntervalSince1970 - 3 * 86400)
        var ts = [timespec(tv_sec: hace3Dias, tv_nsec: 0), timespec(tv_sec: hace3Dias, tv_nsec: 0)]
        XCTAssertEqual(utimensat(AT_FDCWD, archivo.path, &ts, AT_SYMLINK_NOFOLLOW), 0)
        XCTAssertEqual(utimensat(AT_FDCWD, oculto.path, &ts, AT_SYMLINK_NOFOLLOW), 0)

        let antes = try XCTUnwrap(Compresor.EstadoArchivo(ruta: archivo.path))
        XCTAssertEqual(antes.banderas & UInt32(UF_COMPRESSED), 0)

        let comp = Compresion(raices: [raiz.path], minDias: 1, apps: false, ignorarCtime: true)
        let resComp = Compresor.comprimir(comp)
        XCTAssertTrue(resComp.fallos.isEmpty, "Fallos al comprimir: \(resComp.fallos)")
        XCTAssertEqual(resComp.comprimidos, 2)
        XCTAssertGreaterThan(resComp.ahorro, 500_000, "LZFSE Tipo 12 debe ahorrar >500 KB en JSONL/Base64")

        let despues = try XCTUnwrap(Compresor.EstadoArchivo(ruta: archivo.path))
        XCTAssertNotEqual(despues.banderas & UInt32(UF_COMPRESSED), 0, "Debe quedar marcado UF_COMPRESSED")
        XCTAssertLessThan(despues.ocupa, antes.ocupa / 4, "El tamaño real en bloques APFS debe reducirse drásticamente")
        XCTAssertEqual(despues.tamano, antes.tamano)
        XCTAssertEqual(despues.modificado, antes.modificado)
        XCTAssertEqual(try Data(contentsOf: archivo), contenido, "La lectura transparente del kernel debe devolver los mismos bytes")

        let ocultoDespues = try XCTUnwrap(Compresor.EstadoArchivo(ruta: oculto.path))
        XCTAssertNotEqual(ocultoDespues.banderas & UInt32(UF_COMPRESSED), 0)
        XCTAssertNotEqual(ocultoDespues.banderas & UInt32(UF_HIDDEN), 0, "UF_HIDDEN debe preservarse al comprimir")
        XCTAssertEqual(try Data(contentsOf: oculto), contenido)

        // Descompresión nativa en streaming de vuelta a archivo normal.
        let resDes = Compresor.descomprimir([archivo.path, oculto.path], raiz: raiz.path, apps: false)
        XCTAssertTrue(resDes.fallos.isEmpty, "Fallos al descomprimir: \(resDes.fallos)")
        XCTAssertEqual(resDes.comprimidos, 2)

        let restaurado = try XCTUnwrap(Compresor.EstadoArchivo(ruta: archivo.path))
        XCTAssertEqual(restaurado.banderas & UInt32(UF_COMPRESSED), 0)
        XCTAssertEqual(try Data(contentsOf: archivo), contenido)

        let ocultoRestaurado = try XCTUnwrap(Compresor.EstadoArchivo(ruta: oculto.path))
        XCTAssertEqual(ocultoRestaurado.banderas & UInt32(UF_COMPRESSED), 0)
        XCTAssertNotEqual(ocultoRestaurado.banderas & UInt32(UF_HIDDEN), 0, "UF_HIDDEN debe preservarse al descomprimir")
    }

    func testCompresorSeguridadDevolverEscrituraYRecogerRestos() throws {
        // 1. devolverEscritura nunca debe conceder g+w ni o+w.
        let f = tmpDir.appendingPathComponent("permisos.txt")
        try Data("hola".utf8).write(to: f)
        chmod(f.path, 0o444)
        Compresor.devolverEscritura(f.path, modo: 0o666)
        var st = stat()
        XCTAssertEqual(lstat(f.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o7777, 0o444, "devolverEscritura debe rechazar modos con g+w/o+w")

        // Con modo seguro solo para propietario (0o644) sí debe restaurar escritura del propietario.
        Compresor.devolverEscritura(f.path, modo: 0o644)
        XCTAssertEqual(lstat(f.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o7777, 0o644)

        // 2. recogerRestos debe ignorar carpetas temporales con permisos distintos de 0o700 y rutas fuera de la raíz.
        let raiz = tmpDir.appendingPathComponent("raiz-segura")
        let fuera = tmpDir.appendingPathComponent("fuera.txt")
        try FileManager.default.createDirectory(at: raiz, withIntermediateDirectories: true)
        try Data("secreto".utf8).write(to: fuera)
        chmod(fuera.path, 0o444)

        let tempInsegura = raiz.appendingPathComponent(".limpiador-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempInsegura, withIntermediateDirectories: true)
        chmod(tempInsegura.path, 0o755)
        let manifiesto = Compresor.lineaDeManifiesto("0/fuera.txt", 0o644, fuera.path)
        try Data(manifiesto.utf8).write(to: tempInsegura.appendingPathComponent("lote.txt"))

        _ = Compresor.recogerRestos(en: raiz.path)
        XCTAssertEqual(lstat(fuera.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o7777, 0o444, "recogerRestos nunca debe modificar archivos fuera de su raíz ni confiar en 0o755")
    }

    // MARK: - Escudos preventivos, Tamanos.hijos y bloqueos de Gradle / Compresión

    func testEscudoGradlePreventivo() throws {
        XCTAssertFalse(EscudosPreventivos.escudoGradleActivo(en: tmpDir))
        XCTAssertTrue(EscudosPreventivos.activarEscudoGradle(true, en: tmpDir))
        XCTAssertTrue(EscudosPreventivos.escudoGradleActivo(en: tmpDir))
        let script = try String(contentsOf: EscudosPreventivos.rutaScriptGradle(en: tmpDir), encoding: .utf8)
        XCTAssertTrue(script.contains("beforeSettings"))
        XCTAssertTrue(script.contains("settings.caches"))
        XCTAssertTrue(EscudosPreventivos.activarEscudoGradle(false, en: tmpDir))
        XCTAssertFalse(EscudosPreventivos.escudoGradleActivo(en: tmpDir))
    }

    func testTamanosHijosSinDu() throws {
        let sub = tmpDir.appendingPathComponent("subcarpeta")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(repeating: 0x22, count: 120_000).write(to: sub.appendingPathComponent("grande.bin"))
        try Data(repeating: 0x11, count: 20_000).write(to: tmpDir.appendingPathComponent("pequeno.bin"))

        let hijos = Tamanos.hijos(de: tmpDir)
        XCTAssertEqual(hijos.count, 2)
        XCTAssertEqual(hijos.first?.url.lastPathComponent, "subcarpeta")
        XCTAssertGreaterThan(hijos.first?.tamano ?? 0, hijos.last?.tamano ?? 0)
    }

    func testCierreDeAppsIncluyeCompresionYBloqueoGradle() {
        var p = Procesos()
        p.fiable = true
        p.apps = [Procesos.AppAbierta(nombre: "ChatGPT", bundleID: "com.openai.codex", normal: true, pid: 99991, url: nil)]
        p.gradle = true
        p.versionesGradle = ["8.11.1"]
        p.pidsGradleDaemon = [99992]

        var elComp = Elemento(
            nombre: "Comprimir entornos de Codex",
            detalle: "Compresión LZFSE",
            consecuencia: "Ninguna",
            rutas: [tmpDir],
            tamano: 700_000_000,
            categoria: .comprimir,
            riesgo: .seguro
        )
        elComp.accion = .comprimir(Compresion(raices: [tmpDir.path], minDias: 1, apps: false, ignorarCtime: true))
        elComp.marcable = true
        elComp.nivel = .maximo
        elComp.enUso = .app(nombre: "ChatGPT", claves: ["com.openai.codex"])

        let bloqueosApps = CierreDeApps.bloqueos([elComp], p)
        XCTAssertEqual(bloqueosApps.count, 1, "Los elementos .comprimir bloqueados por una app deben ofrecerse en Cerrar y limpiar")
        XCTAssertEqual(bloqueosApps.first?.bundleID, "com.openai.codex")

        var elGradle = Elemento(
            nombre: "Transformaciones de Gradle 8.11.1",
            detalle: "Caché",
            consecuencia: "Se regenera",
            rutas: [tmpDir],
            tamanosRutas: [900_000_000],
            tamano: 900_000_000,
            categoria: .desarrollo,
            riesgo: .seguro
        )
        elGradle.marcable = true
        elGradle.nivel = .maximo
        elGradle.dueno = "Gradle"
        elGradle.enUso = .gradleVersion("8.11.1")

        let bg = CierreDeGradle.bloqueo([elGradle], p)
        XCTAssertNotNil(bg, "Los elementos bloqueados por GradleDaemon ocioso deben ofrecerse en TarjetaGradleBloqueo")
        XCTAssertEqual(bg?.bytes, 900_000_000)
        XCTAssertEqual(bg?.compilando, false)

        p.gradleCompilando = true
        XCTAssertEqual(CierreDeGradle.bloqueo([elGradle], p)?.compilando, true)
    }

    func testClonadorEnCarpetaSoloLectura0500() throws {
        // Carpeta temporal dentro de ~/Library/Caches (permitida por Seguridad.sePuedeModificar para Clonador.unir).
        let base = Rutas.enHome("Library/Caches/com.gustavo.limpiadormac.clon-test-\(UUID().uuidString)")
        let dirOrig = base.appendingPathComponent("orig")
        let dirSoloLectura = base.appendingPathComponent("gen-0500")
        try FileManager.default.createDirectory(at: dirOrig, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirSoloLectura, withIntermediateDirectories: true)
        defer {
            _ = chmod(dirSoloLectura.path, 0o700)
            try? FileManager.default.removeItem(at: base)
        }

        let datos = Data((0..<2_000_000).map { UInt8($0 & 0xFF) })
        let orig = dirOrig.appendingPathComponent("node")
        let copia = dirSoloLectura.appendingPathComponent("node")
        try datos.write(to: orig)
        try datos.write(to: copia)
        XCTAssertEqual(chmod(copia.path, 0o500), 0)
        XCTAssertEqual(chmod(dirSoloLectura.path, 0o500), 0)

        let stOrig = try XCTUnwrap(Compresor.EstadoArchivo(ruta: orig.path))
        let stCopia = try XCTUnwrap(Compresor.EstadoArchivo(ruta: copia.path))
        let union = Clonacion(
            original: .init(ruta: orig.path, tamano: stOrig.tamano, modificado: stOrig.modificado),
            copias: [.init(ruta: copia.path, tamano: stCopia.tamano, modificado: stCopia.modificado)]
        )
        let res = Clonador.unir(union)
        XCTAssertTrue(res.fallos.isEmpty, "Fallos al clonar en carpeta 0500: \(res.fallos)")
        XCTAssertEqual(res.unidas.count, 1)
        XCTAssertGreaterThan(res.ahorro, 1_500_000)

        // Verificar que la carpeta volvió a 0500 y que el contenido sigue intacto.
        var stDir = stat()
        XCTAssertEqual(lstat(dirSoloLectura.path, &stDir), 0)
        XCTAssertEqual(stDir.st_mode & 0o7777, 0o500, "Clonador debe restaurar los permisos 0500 originales")
        XCTAssertEqual(try Data(contentsOf: copia), datos)
    }

    func testCompresorLoteConcurrenteSinCrash() throws {
        // Prueba de estrés real con 16 archivos simultáneos en un lote (ejercita todos los hilos de concurrentPerform).
        let raiz = Rutas.enHome("Library/Caches/com.gustavo.limpiadormac.lote-stress-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: raiz, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: raiz) }

        let hace2Dias = time_t(Date().timeIntervalSince1970 - 2 * 86400)
        var ts = [timespec(tv_sec: hace2Dias, tv_nsec: 0), timespec(tv_sec: hace2Dias, tv_nsec: 0)]
        let bloque = Data(String(repeating: "{\"evento\":\"prueba_lote_lzfse\",\"ok\":true}\n", count: 3500).utf8)
        var rutas: [String] = []
        for i in 0..<16 {
            let u = raiz.appendingPathComponent("archivo_\(i).jsonl")
            try bloque.write(to: u)
            XCTAssertEqual(utimensat(AT_FDCWD, u.path, &ts, AT_SYMLINK_NOFOLLOW), 0)
            rutas.append(u.path)
        }

        let resComp = Compresor.comprimir(Compresion(raices: [raiz.path], minDias: 1, apps: false, ignorarCtime: true))
        XCTAssertTrue(resComp.fallos.isEmpty, "Fallos en lote concurrente: \(resComp.fallos)")
        XCTAssertEqual(resComp.comprimidos, 16)
        XCTAssertGreaterThan(resComp.ahorro, 1_000_000)

        let resDes = Compresor.descomprimir(rutas, raiz: raiz.path, apps: false)
        XCTAssertTrue(resDes.fallos.isEmpty, "Fallos descomprimiendo lote concurrente: \(resDes.fallos)")
        XCTAssertEqual(resDes.comprimidos, 16)
        for p in rutas {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: p)), bloque)
        }
    }

    @MainActor
    func testRenderizadoHojaMaximoYResultadoSinCiclo() throws {
        // Inicializar AppKit offscreen para ejecutar ciclos reales de layout SwiftUI (AttributeGraph).
        _ = NSApplication.shared
        let almacen = Almacen()
        var el1 = Elemento(nombre: "Caché prueba", detalle: "d", consecuencia: "c", rutas: [tmpDir],
                           tamanosRutas: [200_000_000], tamano: 200_000_000, categoria: .cachesApps, riesgo: .seguro, seleccionado: true)
        el1.marcable = true
        el1.nivel = .normal
        almacen.elementos = [el1]
        almacen.analizado = true

        // 1. VistaPrincipal + cambio de secciones (Resumen, Datos del sistema, Categoría).
        let ventana = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 1200, height: 740),
                               styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let hostP = NSHostingView(rootView: VistaPrincipal().environmentObject(almacen).frame(minWidth: 1180, minHeight: 700))
        ventana.contentView = hostP
        hostP.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        almacen.seccion = .sistema
        hostP.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        almacen.seccion = .categoria(.cachesApps)
        almacen.detalle = el1.id
        hostP.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // 2. HojaConfirmacion.
        let hostC = NSHostingView(rootView: HojaConfirmacion().environmentObject(almacen))
        let ventC = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 600, height: 600),
                             styleMask: [.titled], backing: .buffered, defer: false)
        ventC.contentView = hostC
        hostC.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // 3. HojaMaximo: montaje inicial, ejecución de `.task` (escudos), llegada de `informe` con TODAS las tarjetas
        //    (incluyendo bloqueo de Gradle) y transición a `ProgresoLimpieza`.
        let ventM = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 720, height: 760),
                             styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: HojaMaximo().environmentObject(almacen))
        host.frame = NSRect(x: 0, y: 0, width: 680, height: 700)
        ventM.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        host.layoutSubtreeIfNeeded()

        var inf = DatosDelSistema.Informe()
        inf.registros = DatosDelSistema.Registros(bytes: 1_100_000_000)
        inf.restos = [
            DatosDelSistema.Resto(id: "/Library/LaunchDaemons/com.ejemplo.huerfano.plist", titulo: "Huérfano", detalle: "d", bytes: 15_000_000, comando: "sudo rm x"),
            DatosDelSistema.Resto(id: "/System/Library/Caches/com.apple.coresymbolicationd", titulo: "Símbolos", detalle: "d", bytes: nil, comando: "sudo rm y", accion: .simbolosSistema),
        ]
        inf.optAppsRoot = OptimizadorAppsRoot.Resumen(
            apps: [OptimizadorAppsRoot.AppRoot(ruta: "/Applications/Word.app", nombre: "Word", bundleID: "com.ms.word", equipo: "UBF8T346G9", abierta: false)],
            ahorroClonacion: 1_370_000_000, archivosClonables: 1196, ahorroCompresion: 1_090_000_000, archivosComprimibles: 500
        )
        inf.recursos = [
            DatosDelSistema.Recurso(id: .prediccionXcode, titulo: "Modelo predictivo", icono: "hammer", bytes: 2_480_000_000, liberable: 2_480_000_000, que: "q", medida: "m"),
            DatosDelSistema.Recurso(id: .dictado, titulo: "Dictado", icono: "mic", bytes: 1_290_000_000, quiza: 1_290_000_000, que: "q", medida: "m"),
        ]
        EstadoSistema.compartido.inyectarInformeParaPruebas(inf)
        almacen.inyectarBloqueoGradleParaPruebas(
            BloqueoDeGradle(versiones: ["8.14"], pids: [99999], compilando: false, elementos: [el1.id], bytes: el1.tamano)
        )
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        almacen.limpiando = true
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        almacen.limpiando = false
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        // 4. HojaResultado con todas las secciones visibles.
        var res = ResultadoLimpieza(elementosLimpiados: 4, bytesLimpiados: 1_900_000_000, libreAntes: 140_000_000_000,
                                    libreDespues: 141_900_000_000, errores: ["Error ejemplo"], modo: .definitivo,
                                    omitidos: ["Omitido ejemplo"], forzadosAPapelera: 0, restaurables: 0)
        res.maximo = true
        res.comprimido = 1_890_000_000
        res.volveraACrecer = ["cachés"]
        let hostRes = NSHostingView(rootView: HojaResultado(resultado: res).environmentObject(almacen))
        hostRes.frame = NSRect(x: 0, y: 0, width: 520, height: 600)
        ventM.contentView = hostRes
        hostRes.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        EstadoSistema.compartido.inyectarInformeParaPruebas(nil)
    }
}
