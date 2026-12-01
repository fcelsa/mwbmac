import CoreGraphics
import Foundation
import Testing
import MWBProtocol
@testable import MWBInputCapture

/// Controllo inverso: conversione delle coordinate del PC, clic, rotella ed eventi marcati.
/// Gli eventi vengono solo costruiti, mai inviati: il cursore non si muove.
struct MouseInjectorTests {
    let single = [CGRect(x: 0, y: 0, width: 1512, height: 982)]
    /// Display principale 1512×982 e un secondo display più alto a sinistra, più in basso.
    let twoDisplays = [CGRect(x: 0, y: 0, width: 1512, height: 982),
                       CGRect(x: -1920, y: 200, width: 1920, height: 1080)]

    @Test func absoluteCoordinatesCoverTheWholeDesktop() {
        #expect(DesktopMapper.point(x: 0, y: 0, displays: single) == CGPoint(x: 0, y: 0))
        // L'estremo 65535 si ferma all'ultimo punto del display.
        #expect(DesktopMapper.point(x: 65535, y: 65535, displays: single) == CGPoint(x: 1511, y: 981))
        let middle = DesktopMapper.point(x: 32768, y: 32768, displays: single)!
        #expect(abs(middle.x - 756) < 1 && abs(middle.y - 491) < 1)
        // Ingresso osservato sul campo: x = 34 è il bordo sinistro.
        #expect(DesktopMapper.point(x: 34, y: 21025, displays: single)!.x < 1)
        #expect(DesktopMapper.point(x: 0, y: 0, displays: []) == nil)
    }

    @Test func pointsInEmptyAreasLandOnTheNearestDisplay() {
        // Unione: x da -1920 a 1512, y da 0 a 1280. In alto a sinistra non c'è display.
        let topLeft = DesktopMapper.point(x: 0, y: 0, displays: twoDisplays)!
        #expect(topLeft == CGPoint(x: -1920, y: 200))
        // In basso a destra non c'è display: si finisce sul bordo inferiore del principale.
        let bottomRight = DesktopMapper.point(x: 65535, y: 65535, displays: twoDisplays)!
        #expect(bottomRight == CGPoint(x: 1511, y: 981))
        // Un punto valido resta dov'è.
        #expect(DesktopMapper.clamp(CGPoint(x: -100, y: 500), to: twoDisplays) == CGPoint(x: -100, y: 500))
    }

    @Test func clicksAreCountedForDoubleClick() {
        var counter = ClickCounter(interval: 0.5)
        let point = CGPoint(x: 100, y: 100)
        #expect(counter.press(button: 0, at: point, now: 10.0) == 1)
        #expect(counter.press(button: 0, at: point, now: 10.1) == 2)
        #expect(counter.current(button: 0) == 2)
        #expect(counter.press(button: 0, at: point, now: 10.2) == 3)
        // Troppo tardi, troppo lontano, altro pulsante: si riparte da 1.
        #expect(counter.press(button: 0, at: point, now: 11.0) == 1)
        #expect(counter.press(button: 0, at: CGPoint(x: 120, y: 100), now: 11.1) == 1)
        #expect(counter.press(button: 1, at: CGPoint(x: 120, y: 100), now: 11.2) == 1)
    }

    @Test func injectedEventsCarryTheMarker() {
        let injector = MouseInjector()
        let move = injector.events(for: MouseData(x: 32768, y: 32768, flags: WM.mouseMove),
                                   current: .zero, displays: single, now: 1)
        #expect(move.count == 1)
        #expect(move.allSatisfy { SystemLock.isOwnEvent($0) })
        #expect(move.first?.type == .mouseMoved)
    }

    @Test func dragWhileTheButtonIsDownAndReleaseAll() {
        let injector = MouseInjector()
        let here = CGPoint(x: 500, y: 500)
        let down = injector.events(for: MouseData(x: 0, y: 0, flags: WM.lButtonDown), current: here, displays: single, now: 1)
        #expect(down.first?.type == .leftMouseDown)
        #expect(down.first?.location == here)
        #expect(injector.pressedButtons == [0])
        let drag = injector.events(for: MouseData(x: 40000, y: 30000, flags: WM.mouseMove), current: here, displays: single, now: 1.1)
        #expect(drag.first?.type == .leftMouseDragged)
        // Paracadute: il pulsante rimasto giù viene rilasciato.
        let released = injector.releaseEvents(at: here)
        #expect(released.map(\.type) == [.leftMouseUp])
        #expect(injector.pressedButtons.isEmpty)
        // Un rilascio senza pressione non produce eventi.
        #expect(injector.events(for: MouseData(x: 0, y: 0, flags: WM.lButtonUp), current: here, displays: single, now: 2).isEmpty)
    }

    @Test func secondClickIsADoubleClick() {
        let injector = MouseInjector()
        let here = CGPoint(x: 10, y: 10)
        for (index, flags) in [WM.lButtonDown, WM.lButtonUp, WM.lButtonDown, WM.lButtonUp].enumerated() {
            let event = injector.events(for: MouseData(x: 0, y: 0, flags: flags), current: here, displays: single,
                                        now: 5 + Double(index) * 0.1).first
            #expect(event?.getIntegerValueField(.mouseEventClickState) == (index < 2 ? 1 : 2))
        }
    }

    @Test func relativeMovesStayOnTheDesktop() {
        let injector = MouseInjector()
        let move = injector.events(for: MouseData(x: RelativeMouse.encode(-50), y: RelativeMouse.encode(20), flags: WM.mouseMove),
                                   current: CGPoint(x: 10, y: 10), displays: single, now: 1)
        #expect(move.first?.location == CGPoint(x: 0, y: 30))
        // Clic in modo relativo: x = y = 100000, nessuno spostamento.
        let click = injector.events(for: MouseData(x: RelativeMouse.marker, y: RelativeMouse.marker, flags: WM.rButtonDown),
                                    current: CGPoint(x: 10, y: 10), displays: single, now: 2)
        #expect(click.first?.type == .rightMouseDown)
        #expect(click.first?.location == CGPoint(x: 10, y: 10))
    }

    @Test func onlyRelativeMovesReportAMovement() {
        let current = CGPoint(x: 10, y: 10)
        // Spinta oltre il bordo sinistro: posizione riportata sul display, delta intero.
        let push = MouseInjector.relativeMovement(
            for: MouseData(x: RelativeMouse.encode(-50), y: RelativeMouse.encode(0), flags: WM.mouseMove),
            current: current, displays: single)
        #expect(push == InjectedMovement(position: CGPoint(x: 0, y: 10), deltaX: -50, deltaY: 0))
        // Modo assoluto: il ritorno lo decide il PC.
        #expect(MouseInjector.relativeMovement(for: MouseData(x: 34, y: 21025, flags: WM.mouseMove),
                                               current: current, displays: single) == nil)
        // Clic in modo relativo e rotella: nessuno spostamento.
        #expect(MouseInjector.relativeMovement(for: MouseData(x: RelativeMouse.marker, y: RelativeMouse.marker, flags: WM.lButtonDown),
                                               current: current, displays: single) == nil)
        #expect(MouseInjector.relativeMovement(for: MouseData(x: RelativeMouse.encode(-5), y: RelativeMouse.encode(0), flags: WM.mouseMove),
                                               current: current, displays: []) == nil)
    }

    @Test func wheelNotchesBecomeLines() {
        let injector = MouseInjector()
        let up = injector.events(for: MouseData(x: 0, y: 0, wheelDelta: 120, flags: WM.mouseWheel), current: .zero, displays: single, now: 1)
        #expect(up.first?.getIntegerValueField(.scrollWheelEventDeltaAxis1) == 1)
        let down = injector.events(for: MouseData(x: 0, y: 0, wheelDelta: -240, flags: WM.mouseWheel), current: .zero, displays: single, now: 1)
        #expect(down.first?.getIntegerValueField(.scrollWheelEventDeltaAxis1) == -2)
        // Rotella ad alta risoluzione: mezza tacca non basta, due mezze sì.
        #expect(injector.events(for: MouseData(x: 0, y: 0, wheelDelta: 60, flags: WM.mouseWheel), current: .zero, displays: single, now: 1).isEmpty)
        #expect(injector.events(for: MouseData(x: 0, y: 0, wheelDelta: 60, flags: WM.mouseWheel), current: .zero, displays: single, now: 1).count == 1)
        // Orizzontale: a destra su Windows, asse 2 negativo su macOS.
        let right = injector.events(for: MouseData(x: 0, y: 0, wheelDelta: 120, flags: WM.mouseHWheel), current: .zero, displays: single, now: 1)
        #expect(right.first?.getIntegerValueField(.scrollWheelEventDeltaAxis2) == -1)
    }
}
