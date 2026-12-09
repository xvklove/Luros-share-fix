import LurosProtocol

/// Supervises the mobile JS plugin host process (`Luros --plugin-host`).
enum PluginsHandler: DomainHandler {
    static func handle(_ request: HostRequest, host: SessionHost) async -> HostReply {
        switch request.operation {
        case .pluginHostEnsure:
            return await request.serve(PluginHostEnsureRequest.self) { req in
                host.pluginHostSupervisor.ensure(forceStart: req.forceStart)
            }
        case .pluginHostRestart:
            return await request.serve(PluginHostRestartRequest.self) { _ in
                host.pluginHostSupervisor.restart()
            }
        case .pluginHostStatus:
            return await request.serve(PluginHostStatusRequest.self) { _ in
                host.pluginHostSupervisor.status()
            }
        default:
            return request.fail(LurosError(.badRequest, "\(request.operation.rawValue) is not a plugin host operation"))
        }
    }
}
