import AppKit
import Testing
@testable import QuotaCore
@testable import QuotaMiniUI

@Suite struct StatusBarRendererTests {
    @Test func itemsKeepServiceOrderAndLabels() {
        let readings = [
            QuotaReading(service: .antigravity, status: .ok(remainingPercent: 48, resetsAt: nil)),
            QuotaReading(service: .codex, status: .needsLogin("x")),
        ]
        let items = StatusBarRenderer.items(from: readings)
        #expect(items.map(\.service) == [.codex, .claude, .antigravity])
        #expect(items.map(\.label) == ["?", StatusBarRenderer.pendingLabel, "48%"])
    }

    @Test func usedDisplayFlipsOnlyPercentages() {
        let readings = [
            QuotaReading(service: .codex, status: .ok(remainingPercent: 64, resetsAt: nil)),
            QuotaReading(service: .claude, status: .failed("x")),
        ]
        let items = StatusBarRenderer.items(from: readings, display: .used)
        #expect(items.map(\.label) == ["36%", "-", StatusBarRenderer.pendingLabel])
    }

    @Test func versionLabelComesFromInfoPlist() {
        #expect(AppVersion.label(from: ["CFBundleShortVersionString": "1.2.3"]) == "v1.2.3")
        #expect(AppVersion.label(from: ["CFBundleShortVersionString": ""]) == nil)
        #expect(AppVersion.label(from: [:]) == nil)
        #expect(AppVersion.label(from: nil) == nil)
    }

    /// 디스플레이별 메뉴바 높이(비노치 24pt · 노치 34~44pt · 자동 숨김 · 다중 화면)에 맞춰 항목 영역을 계산한다.
    @Test func statusItemHitRectMatchesDisplayMenuBar() throws {
        // 16형 MBP 노치(34pt 메뉴바): `NSStatusBarWindow.frame`(33pt, 하단 1pt 경계선 위)을 그대로 쓴다.
        let mbp16 = AppController.ScreenMetrics(
            frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            visibleFrame: CGRect(x: 0, y: 0, width: 1728, height: 1083)
        )
        let mbp16Hit = try #require(AppController.statusItemHitRect(
            windowFrame: CGRect(x: 1029, y: 1084, width: 169, height: 33),
            screens: [mbp16],
            preferredScreen: mbp16
        ))
        #expect(mbp16Hit == CGRect(x: 1029, y: 1084, width: 169, height: 33))
        #expect(mbp16Hit.contains(CGPoint(x: 1030, y: 1116.5)))
        #expect(mbp16Hit.contains(CGPoint(x: 1113, y: 1084.5)))
        #expect(!mbp16Hit.contains(CGPoint(x: 1113, y: 1083.5)))  // 메뉴바 하단 1pt 경계선은 클릭이 안 닿으므로 바깥 취급

        // 비노치 외부 모니터(24pt 메뉴바): 메뉴바 바로 아래 1pt도 바깥 클릭으로 본다(5pt 누출 방지).
        let nonNotch = AppController.ScreenMetrics(
            frame: CGRect(x: 1728, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 1728, y: 0, width: 1920, height: 1056)
        )
        let nonNotchHit = try #require(AppController.statusItemHitRect(
            windowFrame: CGRect(x: 3200, y: 1057, width: 169, height: 23),
            screens: [mbp16, nonNotch],
            preferredScreen: nonNotch
        ))
        #expect(nonNotchHit == CGRect(x: 3200, y: 1057, width: 169, height: 23))
        #expect(!nonNotchHit.contains(CGPoint(x: 3250, y: 1055)))
        #expect(!nonNotchHit.contains(CGPoint(x: 3250, y: 1052)))

        // 14형 MBP "더 넓은 공간"(44pt 노치 메뉴바, 창 높이가 22pt로 보고되는 환경에서도 상단·하단 클릭 영역 보정).
        let tallNotch = AppController.ScreenMetrics(
            frame: CGRect(x: 0, y: 0, width: 1800, height: 1169),
            visibleFrame: CGRect(x: 0, y: 0, width: 1800, height: 1125)
        )
        let tallHit = try #require(AppController.statusItemHitRect(
            windowFrame: CGRect(x: 1100, y: 1136, width: 169, height: 22),
            screens: [tallNotch],
            preferredScreen: tallNotch
        ))
        #expect(tallHit == CGRect(x: 1100, y: 1126, width: 169, height: 43))
        #expect(tallHit.contains(CGPoint(x: 1180, y: 1168.5)))
        #expect(tallHit.contains(CGPoint(x: 1180, y: 1126.5)))
        #expect(!tallHit.contains(CGPoint(x: 1180, y: 1124.5)))

        // 메뉴바 자동 숨김: 화면 위로 숨었으면 nil(화면 상단 클릭을 가로채지 않음), 내려왔으면 보이는 창 범위만 인정.
        let autoHide = AppController.ScreenMetrics(
            frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            visibleFrame: CGRect(x: 0, y: 0, width: 1728, height: 1117)
        )
        #expect(AppController.statusItemHitRect(
            windowFrame: CGRect(x: 1029, y: 1117, width: 169, height: 33),
            screens: [autoHide],
            preferredScreen: nil
        ) == nil)
        let revealed = try #require(AppController.statusItemHitRect(
            windowFrame: CGRect(x: 1029, y: 1084, width: 169, height: 33),
            screens: [autoHide],
            preferredScreen: autoHide
        ))
        #expect(revealed == CGRect(x: 1029, y: 1084, width: 169, height: 33))

        // 왼쪽 보조 모니터(음수 X 좌표): preferredScreen이 다른 화면을 가리켜도 실제 창이 속한 화면을 찾는다.
        let leftMonitor = AppController.ScreenMetrics(
            frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1056)
        )
        let leftHit = try #require(AppController.statusItemHitRect(
            windowFrame: CGRect(x: -400, y: 1057, width: 169, height: 23),
            screens: [mbp16, leftMonitor],
            preferredScreen: mbp16
        ))
        #expect(leftHit == CGRect(x: -400, y: 1057, width: 169, height: 23))
    }

    @Test func hiddenStatusItemDoesNotClaimTheScreenAbove() throws {
        let lower = AppController.ScreenMetrics(
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080)
        )
        let upper = AppController.ScreenMetrics(
            frame: CGRect(x: 0, y: 1080, width: 1728, height: 1117),
            visibleFrame: CGRect(x: 0, y: 1080, width: 1728, height: 1083)
        )
        // 아래 화면 위로 숨은 창은 위 화면의 맨 아래에 놓인다. 그 화면의 메뉴바는 아니다.
        let hidden = CGRect(x: 1029, y: 1080, width: 169, height: 23)
        for screen in [upper, AppController.ScreenMetrics(frame: upper.frame, visibleFrame: upper.frame)] {
            #expect(AppController.statusItemHitRect(
                windowFrame: hidden, screens: [lower, screen], preferredScreen: screen
            ) == nil)
        }
        // 실제로 위 화면 메뉴바로 옮겼다면 window.screen 갱신 전에도 찾아야 한다.
        let moved = try #require(AppController.statusItemHitRect(
            windowFrame: CGRect(x: 1029, y: 2174, width: 169, height: 23),
            screens: [lower, upper], preferredScreen: lower
        ))
        #expect(moved.contains(CGPoint(x: 1113, y: 2187)))
        #expect(!moved.contains(CGPoint(x: 1113, y: 1500)))
    }

    @Test func partiallyHiddenStatusItemUsesOnlyVisibleArea() {
        let screen = AppController.ScreenMetrics(
            frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            visibleFrame: CGRect(x: 0, y: 0, width: 1728, height: 1083)
        )
        let visible = AppController.statusItemHitRect(
            windowFrame: CGRect(x: 1029, y: 1116, width: 169, height: 33), screens: [screen]
        )
        #expect(visible == CGRect(x: 1029, y: 1116, width: 169, height: 1))
    }

    @Test func statusItemMouseEdgesIncludeTopAndLeftOnly() {
        let rect = CGRect(x: 1029, y: 1084, width: 169, height: 33)
        for (point, inside) in [
            (CGPoint(x: 1113, y: 1117.5), false), (CGPoint(x: 1113, y: 1117), true),
            (CGPoint(x: 1113, y: 1116.5), true), (CGPoint(x: 1113, y: 1084.5), true),
            (CGPoint(x: 1113, y: 1084), false), (CGPoint(x: 1113, y: 1083.5), false),
            (CGPoint(x: 1029, y: 1100), true), (CGPoint(x: 1198, y: 1100), false),
        ] {
            #expect(AppController.isStatusItemToggleClick(
                type: .leftMouseDown, modifiers: [], location: point, hitRect: rect
            ) == inside)
            #expect(AppController.shouldCloseOnResignActive(
                leftMousePressed: true, recentStatusItemMouseDown: false,
                modifiers: [], mouseLocation: point, hitRect: rect
            ) == !inside)
        }
    }

    @Test func quickMoveAfterStatusItemPressDoesNotCloseBeforeToggle() {
        let rect = CGRect(x: 1029, y: 1084, width: 169, height: 33)
        let down = AppController.isStatusItemToggleClick(
            type: .leftMouseDown, modifiers: [], location: CGPoint(x: 1113, y: 1100), hitRect: rect
        )
        // 전역 감시가 항목 클릭을 확인한 직후 커서가 밖으로 이동하고 비활성화 알림이 온다.
        let moved = CGPoint(x: 1113, y: 1080)
        for pressed in [true, false] {
            #expect(!AppController.shouldCloseOnResignActive(
                leftMousePressed: pressed, recentStatusItemMouseDown: down,
                modifiers: [], mouseLocation: moved, hitRect: rect
            ))
        }
        // 유효 시간이 끝났거나 키보드로 앱을 전환하면 닫아야 한다.
        #expect(AppController.shouldCloseOnResignActive(
            leftMousePressed: false, recentStatusItemMouseDown: false,
            modifiers: [], mouseLocation: moved, hitRect: rect
        ))
        #expect(AppController.shouldCloseOnResignActive(
            leftMousePressed: false, recentStatusItemMouseDown: down,
            modifiers: [.command], mouseLocation: moved, hitRect: rect
        ))
    }

    /// 전역 감시와 비활성화 알림은 일반 좌클릭만 `togglePopover`에 맡기고, 우클릭·가운데 클릭·⌘/⌃ 클릭·키보드 전환은 닫는다.
    @Test func outsideClickAndResignActiveFilterNonToggleEvents() {
        let hit = CGRect(x: 1029, y: 1083, width: 169, height: 34)
        let inside = CGPoint(x: 1113, y: 1100)
        let outside = CGPoint(x: 700, y: 517)

        // 일반 좌클릭(Caps Lock·Option·Shift 포함)만 항목 클릭으로 무시한다.
        #expect(AppController.isStatusItemToggleClick(type: .leftMouseDown, modifiers: [], location: inside, hitRect: hit))
        #expect(AppController.isStatusItemToggleClick(type: .leftMouseDown, modifiers: [.capsLock], location: inside, hitRect: hit))
        #expect(AppController.isStatusItemToggleClick(type: .leftMouseDown, modifiers: [.option], location: inside, hitRect: hit))

        // 우클릭·가운데 클릭·⌘/⌃ 클릭·바깥 클릭·숨김(nil)은 모두 닫기 대상이다.
        #expect(!AppController.isStatusItemToggleClick(type: .rightMouseDown, modifiers: [], location: inside, hitRect: hit))
        #expect(!AppController.isStatusItemToggleClick(type: .otherMouseDown, modifiers: [], location: inside, hitRect: hit))
        #expect(!AppController.isStatusItemToggleClick(type: .leftMouseDown, modifiers: [.command], location: inside, hitRect: hit))
        #expect(!AppController.isStatusItemToggleClick(type: .leftMouseDown, modifiers: [.control], location: inside, hitRect: hit))
        #expect(!AppController.isStatusItemToggleClick(type: .leftMouseDown, modifiers: [], location: outside, hitRect: hit))
        #expect(!AppController.isStatusItemToggleClick(type: .leftMouseDown, modifiers: [], location: inside, hitRect: nil))

        // 비활성화(didResignActive): ⌘Tab 등 키보드 전환은 커서가 항목 위에 있어도 닫는다.
        #expect(AppController.shouldCloseOnResignActive(
            leftMousePressed: false, recentStatusItemMouseDown: false, modifiers: [], mouseLocation: inside, hitRect: hit
        ))
        // 항목 위 일반 좌클릭(또는 직전 짧은 탭)으로 인한 비활성화는 `togglePopover`가 닫도록 건너뛴다.
        #expect(!AppController.shouldCloseOnResignActive(
            leftMousePressed: true, recentStatusItemMouseDown: false, modifiers: [], mouseLocation: inside, hitRect: hit
        ))
        #expect(!AppController.shouldCloseOnResignActive(
            leftMousePressed: false, recentStatusItemMouseDown: true, modifiers: [], mouseLocation: inside, hitRect: hit
        ))
        // ⌘/⌃ 클릭이나 바깥 클릭으로 비활성화된 경우에는 즉시 닫는다.
        #expect(AppController.shouldCloseOnResignActive(
            leftMousePressed: true, recentStatusItemMouseDown: false, modifiers: [.command], mouseLocation: inside, hitRect: hit
        ))
        #expect(AppController.shouldCloseOnResignActive(
            leftMousePressed: true, recentStatusItemMouseDown: false, modifiers: [.control], mouseLocation: inside, hitRect: hit
        ))
        #expect(AppController.shouldCloseOnResignActive(
            leftMousePressed: true, recentStatusItemMouseDown: false, modifiers: [], mouseLocation: outside, hitRect: hit
        ))
    }

    @Test func layoutUsesNarrowGaps() {
        let items = [Service.codex, .claude, .antigravity].map { StatusBarRenderer.Item(service: $0, label: "70%") }
        let layout = StatusBarRenderer.layout(for: items, height: 24)
        #expect(layout.slots.count == 3)
        for (a, b) in zip(layout.slots, layout.slots.dropFirst()) {
            // 앞 숫자 끝 → 다음 로고 시작 = itemGap
            let gap = b.iconRect.minX - (a.textOrigin.x + a.textWidth)
            #expect(abs(gap - StatusBarRenderer.itemGap) < 0.001)
            #expect(gap >= 5 && gap <= 7, "100% 뒤에서도 구분되면서 촘촘해야 함")
        }
        for s in layout.slots {
            #expect(abs(s.textOrigin.x - s.iconRect.maxX - StatusBarRenderer.iconToText(for: s.service)) < 0.001)
            #expect(s.iconRect.minY >= 0 && s.iconRect.maxY <= 24)
        }
        #expect(StatusBarRenderer.iconToText(for: .codex) == 2.0)
        #expect(StatusBarRenderer.iconToText(for: .claude) == 2.0)
        #expect(StatusBarRenderer.iconToText(for: .antigravity) == 1.0)
        let last = layout.slots[2]
        #expect(layout.size.width == ceil(last.textOrigin.x + last.textWidth))
    }

    @Test func sameDigitCountGivesSameWidth() {
        // 고정폭 숫자: 값이 바뀌어도 자릿수가 같으면 폭이 그대로(흔들림 없음)
        func width(_ label: String) -> CGFloat {
            StatusBarRenderer.layout(for: [.init(service: .codex, label: label)], height: 24).size.width
        }
        #expect(width("11%") == width("88%"))
        #expect(width("1%") == width("7%"))
    }

    /// 켤 때(`…`)·오류(`?`·`-`)·한 자리 %로 바뀌어도 메뉴바 폭이 두 자리 % 때와 같아야 한다(왼쪽 항목이 밀리지 않게).
    @Test func shortLabelsKeepTwoDigitWidth() {
        func width(_ labels: [String]) -> CGFloat {
            let items = zip(Service.allCases, labels).map { StatusBarRenderer.Item(service: $0, label: $1) }
            return StatusBarRenderer.layout(for: items, height: 24).size.width
        }
        let twoDigits = width(["64%", "25%", "10%"])
        #expect(width(["…", "…", "…"]) == twoDigits)
        #expect(width(["?", "-", "5%"]) == twoDigits)
        #expect(width(["0%", "9%", "99%"]) == twoDigits)
        // 100%만 한 자리만큼 넓어진다
        let oneDigit = width(["100%", "25%", "10%"]) - twoDigits
        #expect(oneDigit > 0 && oneDigit <= 9)
    }

    /// 빈 자리는 숫자 뒤에 둔다: 로고→숫자 간격은 라벨과 상관없이 각 서비스의 지정 간격과 같다.
    @Test func paddingGoesAfterLabel() {
        let items = [StatusBarRenderer.Item(service: .codex, label: "5%"),
                     StatusBarRenderer.Item(service: .claude, label: "64%"),
                     StatusBarRenderer.Item(service: .antigravity, label: "8%")]
        let layout = StatusBarRenderer.layout(for: items, height: 24)
        for s in layout.slots {
            #expect(abs(s.textOrigin.x - s.iconRect.maxX - StatusBarRenderer.iconToText(for: s.service)) < 0.001)
        }
        #expect(layout.slots[0].textWidth == layout.slots[1].textWidth)
        #expect(layout.slots[1].textWidth == layout.slots[2].textWidth)
    }

    @MainActor @Test func imageIsTemplateWithAccessibilityText() {
        let items = StatusBarRenderer.items(from: [QuotaReading(service: .claude, status: .failed("x"))])
        let image = StatusBarRenderer.image(for: items, height: 22)
        #expect(image.isTemplate)
        #expect(image.size.height == 22)
        #expect(image.accessibilityDescription == "Codex …, Claude -, Antigravity …")
    }

    @MainActor @Test func allIconsLoadFromSVG() {
        for s in Service.allCases {
            let image = ServiceIcons.image(for: s)
            #expect(image != nil, "\(s) 로고를 읽지 못함")
            #expect(image?.size == CGSize(width: 100, height: 100))
        }
    }

    @Test func antigravityIconAppliesOpticalScaleCenteredInSlot() {
        let slotRect = CGRect(x: 10, y: 4, width: StatusBarRenderer.iconSize, height: StatusBarRenderer.iconSize)
        let codexRect = StatusBarRenderer.iconDrawRect(for: .codex, in: slotRect)
        let claudeRect = StatusBarRenderer.iconDrawRect(for: .claude, in: slotRect)
        let agyRect = StatusBarRenderer.iconDrawRect(for: .antigravity, in: slotRect)

        #expect(codexRect == slotRect)
        #expect(claudeRect == slotRect)
        #expect(agyRect.width < slotRect.width)
        #expect(agyRect.height < slotRect.height)
        #expect(abs(agyRect.midX - slotRect.midX) < 0.001)
        #expect(abs(agyRect.midY - slotRect.midY) < 0.001)
    }

    @MainActor @Test func previewPNGHasTwoBandsAt2x() throws {
        let items = StatusBarRenderer.items(from: [])
        let data = try #require(PreviewRenderer.png(for: items, height: 24))
        let rep = try #require(NSBitmapImageRep(data: data))
        #expect(rep.pixelsHigh == 24 * 2 * 2)
    }

    @Test func enabledServicesFilterItemsWidthAndAccessibility() {
        let readings = [
            QuotaReading(service: .codex, status: .ok(remainingPercent: 64, resetsAt: nil)),
            QuotaReading(service: .claude, status: .ok(remainingPercent: 25, resetsAt: nil)),
            QuotaReading(service: .antigravity, status: .ok(remainingPercent: 48, resetsAt: nil)),
        ]

        let one = StatusBarRenderer.items(from: readings, enabledServices: [.claude])
        let two = StatusBarRenderer.items(from: readings, enabledServices: [.antigravity, .codex])
        let three = StatusBarRenderer.items(from: readings, enabledServices: Service.allCases)

        #expect(one.map(\.service) == [.claude])
        #expect(two.map(\.service) == [.codex, .antigravity])
        #expect(three.map(\.service) == [.codex, .claude, .antigravity])

        let w1 = StatusBarRenderer.layout(for: one, height: 24).size.width
        let w2 = StatusBarRenderer.layout(for: two, height: 24).size.width
        let w3 = StatusBarRenderer.layout(for: three, height: 24).size.width
        #expect(w1 < w2 && w2 < w3)

        #expect(StatusBarRenderer.accessibilityText(for: one) == "Claude 25%")
        #expect(StatusBarRenderer.accessibilityText(for: two) == "Codex 64%, Antigravity 48%")
    }

    @MainActor @Test func popoverPNGSupportsServiceSubsets() throws {
        let readings = [
            QuotaReading(service: .codex, status: .ok(remainingPercent: 64, resetsAt: Date().addingTimeInterval(3600))),
        ]
        for subset: [Service] in [[.codex], [.codex, .claude], Service.allCases] {
            for style in MenuBarStyle.allCases {
                let data = try #require(
                    PreviewRenderer.popoverPNG(
                        readings: readings,
                        enabledServices: subset,
                        menuBarStyle: style,
                        lastUpdated: Date()
                    )
                )
                #expect(!data.isEmpty)
            }
        }
    }

    @Test func compactLayoutScalesRowsAndShrinksWidthForOneTwoThreeServices() {
        let one = [StatusBarRenderer.Item(service: .claude, label: "84%")]
        let two = [
            StatusBarRenderer.Item(service: .codex, label: "100%"),
            StatusBarRenderer.Item(service: .claude, label: "84%"),
        ]
        let three = [
            StatusBarRenderer.Item(service: .codex, label: "100%"),
            StatusBarRenderer.Item(service: .claude, label: "84%"),
            StatusBarRenderer.Item(service: .antigravity, label: "86%"),
        ]

        let l1 = StatusBarRenderer.compactLayout(for: one, height: 22)
        let l2 = StatusBarRenderer.compactLayout(for: two, height: 22)
        let l3 = StatusBarRenderer.compactLayout(for: three, height: 22)
        let standard3 = StatusBarRenderer.layout(for: three, height: 22)

        #expect(l1.rows.count == 1 && l1.rows[0].label == "84%")
        #expect(l1.size.height == 22 && l1.fontSize == 13.0 && !l1.rightAlignText)

        #expect(l2.rows.count == 2 && l2.rows.map(\.label) == ["100", "84"])
        #expect(l2.size.height == 22 && l2.fontSize == 10.5 && l2.rightAlignText)
        #expect(l2.rows[0].centerY > l2.rows[1].centerY, "첫 번째 서비스가 위쪽 행이어야 함")

        #expect(l3.rows.count == 3 && l3.rows.map(\.label) == ["100", "84", "86"])
        #expect(l3.size.height == 24 && l3.fontSize == 8.0 && l3.rightAlignText)
        #expect(l3.rows[0].centerY > l3.rows[1].centerY && l3.rows[1].centerY > l3.rows[2].centerY)

        // 초미니 3줄은 기존 가로 1줄 폭 대비 대폭 줄어든다(1모델 폭 51pt 이내).
        #expect(l3.size.width < 30 && l3.size.width < standard3.size.width * 0.25)
        // 모든 행의 도트 외곽 링이 캔버스 세로 범위 안에 들어간다.
        for layout in [l1, l2, l3] {
            for row in layout.rows {
                let halo = row.dotRect.insetBy(dx: -layout.haloOutset, dy: -layout.haloOutset)
                #expect(halo.minY >= 0 && halo.maxY <= layout.size.height)
                #expect(halo.minX >= 0 && halo.maxX < row.textMinX)
            }
        }
    }

    @Test func compactLayoutKeepsShortLabelsStableAndExpandsFor100() {
        func compactWidth(_ labels: [String]) -> CGFloat {
            let items = zip(Service.allCases, labels).map { StatusBarRenderer.Item(service: $0, label: $1) }
            return StatusBarRenderer.compactLayout(for: items, height: 22).size.width
        }

        // 3줄: 두 자리·한 자리·특수 기호는 같은 폭 유지, 100만 한 자리만큼 넓어짐
        let twoDigit3 = compactWidth(["84%", "86%", "64%"])
        #expect(compactWidth(["9%", "?", "-"]) == twoDigit3)
        #expect(compactWidth(["…", "…", "…"]) == twoDigit3)
        let with100 = compactWidth(["100%", "84%", "86%"])
        #expect(with100 > twoDigit3 && with100 <= 27)

        // 1줄: 84%·9%·? 모두 동일 폭, 100%만 확장되어 도트와 겹치지 않음
        let one84 = StatusBarRenderer.compactLayout(for: [.init(service: .codex, label: "84%")], height: 22)
        let oneQ = StatusBarRenderer.compactLayout(for: [.init(service: .codex, label: "?")], height: 22)
        let one100 = StatusBarRenderer.compactLayout(for: [.init(service: .codex, label: "100%")], height: 22)
        #expect(one84.size.width == oneQ.size.width)
        #expect(one100.size.width > one84.size.width)
        #expect(one100.rows[0].label == "100%")
        #expect(oneQ.rows[0].label == "?")

        // 빈 목록 방어
        let empty = StatusBarRenderer.compactLayout(for: [], height: 22)
        #expect(empty.rows.isEmpty && empty.size.width == 0)
    }

    @MainActor @Test func compactImageIsNonTemplateAndRendersLightAndDarkBands() throws {
        let items = [
            StatusBarRenderer.Item(service: .codex, label: "100%"),
            StatusBarRenderer.Item(service: .claude, label: "84%"),
            StatusBarRenderer.Item(service: .antigravity, label: "86%"),
        ]
        let image = StatusBarRenderer.image(for: items, style: .compact, height: 22)
        #expect(!image.isTemplate)
        #expect(image.size.height == 24)
        #expect(image.accessibilityDescription == "Codex 100%, Claude 84%, Antigravity 86%")

        // 다크·라이트 외관 판별 검증
        #expect(StatusBarRenderer.isDarkMenuBarAppearance(try #require(NSAppearance(named: .darkAqua))))
        #expect(StatusBarRenderer.isDarkMenuBarAppearance(try #require(NSAppearance(named: .vibrantDark))))
        #expect(!StatusBarRenderer.isDarkMenuBarAppearance(try #require(NSAppearance(named: .aqua))))
        #expect(!StatusBarRenderer.isDarkMenuBarAppearance(try #require(NSAppearance(named: .vibrantLight))))

        // PreviewRenderer에서 라이트·다크 양쪽 밴드 정상 렌더링(1·2·3개)
        for subset in [Array(items.prefix(1)), Array(items.prefix(2)), items] {
            let data = try #require(PreviewRenderer.png(for: subset, style: .compact, height: 24))
            let rep = try #require(NSBitmapImageRep(data: data))
            #expect(rep.pixelsHigh == 24 * 2 * 2)
        }
    }

    @Test func popoverAnchorRectCentersHorizontallyOnDrawnImage() {
        let bounds = CGRect(x: 0, y: 0, width: 37, height: 24)
        // 버튼 안 이미지가 좌우 비대칭 여백을 가지더라도 실제 그려진 이미지 정중앙을 기준으로 삼는다.
        let imageRect = CGRect(x: 8, y: 0, width: 25, height: 24)
        let anchor = AppController.popoverAnchorRect(buttonBounds: bounds, imageRect: imageRect)
        #expect(anchor == CGRect(x: 8, y: 0, width: 25, height: 24))
        #expect(anchor.midX == imageRect.midX)

        // 이미지 영역이 없거나 버튼 범위를 벗어나면 안전하게 buttonBounds로 폴백한다.
        #expect(AppController.popoverAnchorRect(buttonBounds: bounds, imageRect: nil) == bounds)
        #expect(AppController.popoverAnchorRect(buttonBounds: bounds, imageRect: .zero) == bounds)
        #expect(AppController.popoverAnchorRect(buttonBounds: bounds, imageRect: CGRect(x: -4, y: 0, width: 45, height: 24)) == bounds)
    }
}
