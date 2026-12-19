import AppKit
import QuotaMiniUI

// Dock 아이콘 없이 메뉴바에만 나타나는 앱.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = AppController()
app.run()
_ = controller  // 앱이 끝날 때까지 붙잡아 둔다.
