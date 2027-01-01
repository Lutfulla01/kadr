// Kadr — «Не спать»: Мак не засыпает, пока режим не выключат или пока открыта выбранная программа.
import AppKit
import IOKit.pwr_mgt

final class KeepAwake {
    enum Mode: Equatable {
        case off, indefinite
        case app(pid: pid_t, name: String)
    }

    static let shared = KeepAwake()

    /// Прежний и новый режим. off → off: система отказала в запрете сна.
    var onChange: ((_ old: Mode, _ new: Mode) -> Void)?
    private(set) var mode = Mode.off
    private var assertions: [IOPMAssertionID] = []

    private init() {
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] n in
            guard let self, case .app(let pid, _) = self.mode,
                  let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier == pid else { return }
            self.set(.off)
        }
    }

    /// Сочетание и пункт меню: включает бессрочно, выключает любой режим.
    func toggle() { set(mode == .off ? .indefinite : .off) }

    /// Пункт с программой: привязывает к ней, повторный выбор выключает.
    func toggle(app: NSRunningApplication) {
        guard !app.isTerminated else { return }
        let m = Mode.app(pid: app.processIdentifier, name: app.localizedName ?? app.bundleIdentifier ?? "?")
        set(mode == m ? .off : m)
    }

    func set(_ new: Mode) {
        guard new != mode else { return }
        let old = mode
        mode = new
        reapply()
        KadrLog.write("не спать: \(mode)")
        onChange?(old, mode)
    }

    /// Ставит запреты сна заново (смена режима или настройки экрана). Старые снимаются после новых, без просвета.
    /// Запрет сна системы нужен и при включённом экране: экран можно погасить вручную.
    func reapply() {
        let previous = assertions
        assertions = []
        if mode != .off {
            hold(kIOPMAssertPreventUserIdleSystemSleep)
            if Prefs.keepAwakeDisplay { hold(kIOPMAssertPreventUserIdleDisplaySleep) }
            if assertions.isEmpty { mode = .off }
        }
        previous.forEach { IOPMAssertionRelease($0) }
    }

    private func hold(_ type: String) {
        var id = IOPMAssertionID(0)
        let r = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                            "Kadr: Keep Awake" as CFString, &id)
        if r == kIOReturnSuccess { assertions.append(id) } else { KadrLog.write("не спать: отказ \(type), код \(r)") }
    }
}

/// `Kadr --awake-test`: настоящие запреты сна этого процесса и привязка к своей копии Калькулятора.
enum KeepAwakeSelfTest {
    static func run() -> Bool {
        var ok = true
        func check(_ what: String, _ pass: Bool) { print(pass ? "OK  " : "СБОЙ", what); ok = ok && pass }
        /// Типы запретов сна, которые система числит за этим процессом.
        func held() -> Set<String> {
            var d: Unmanaged<CFDictionary>?
            guard IOPMCopyAssertionsByProcess(&d) == kIOReturnSuccess,
                  let all = d?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return ["?"] }
            return Set((all[NSNumber(value: getpid())] ?? []).compactMap { $0[kIOPMAssertionTypeKey] as? String })
        }
        func wait(_ seconds: Double, until done: () -> Bool) {
            let end = Date().addingTimeInterval(seconds)
            while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        }
        let system = kIOPMAssertPreventUserIdleSystemSleep, display = kIOPMAssertPreventUserIdleDisplaySleep
        let k = KeepAwake.shared
        // Настройка экрана меняется только в памяти процесса: настоящие настройки не трогаем.
        func keepDisplay(_ on: Bool) { Prefs.d.setVolatileDomain(["keepAwakeDisplay": on], forName: UserDefaults.argumentDomain) }

        keepDisplay(true)
        check("сначала выключено", k.mode == .off && held().isEmpty)
        k.toggle()
        check("бессрочно: держит систему и экран", k.mode == .indefinite && held() == [system, display])
        keepDisplay(false); k.reapply()
        check("экрану можно гаснуть: держит только систему", held() == [system])
        k.toggle()
        check("выключено: запретов нет", k.mode == .off && held().isEmpty)

        let conf = NSWorkspace.OpenConfiguration()
        conf.activates = false
        conf.hides = true
        conf.addsToRecentItems = false
        conf.createsNewApplicationInstance = true   // открытый пользователем Калькулятор не трогаем
        var calc: NSRunningApplication?
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Calculator.app"), configuration: conf) { app, _ in
            DispatchQueue.main.async { calc = app }
        }
        wait(10) { calc?.isFinishedLaunching == true }
        guard let calc else { check("Калькулятор запущен", false); return false }
        k.toggle(app: calc)
        check("пока открыта программа: держит", k.mode != .off && held() == [system])
        calc.terminate()
        wait(10) { k.mode == .off }
        check("программа закрыта: выключилось само", k.mode == .off && held().isEmpty)
        if !calc.isTerminated { calc.forceTerminate() }
        return ok
    }
}
