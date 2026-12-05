// SPDX-License-Identifier: GPL-3.0-only
import Adwaita
import Glibc

@main
struct BlendApp {
    @MainActor
    static func main() {
        let app = Application(id: "io.github.novesce.Blend")
        var current: BlendWindow?
        app.onActivate {
            if current == nil {
                let controller = BlendWindow(app: app)
                controller.window.onCloseRequest {
                    current = nil
                    return false
                }
                current = controller
            }
            current?.window.present()
        }
        exit(Int32(app.run()))
    }
}
