import Foundation
import RDModels

public enum RemoteManagementResult: Sendable, Equatable {
    case ok
    case notFound
    case failed(String)
}

public enum RemoteAppDeleteResult: Sendable, Equatable {
    case deleted([String])
    case notFound
    case failed(String)
}

/// iPhone·iPad에서 Mac의 검토 취소·파일 삭제·빌드/앱 전체 삭제·프로젝트 조회/삭제를 실행하는 처리기.
public protocol RemoteManagementHandler: Sendable {
    func withdrawReview(id: String) async -> RemoteManagementResult
    func deleteResource(id: String) async -> RemoteManagementResult
    func deleteBuild(id: String) async -> RemoteManagementResult
    func deleteApp(bundleID: String) async -> RemoteAppDeleteResult
    func listProjects() async -> [RemoteProjectSummary]
    func deleteProject(id: String) async -> RemoteManagementResult
}

extension RemoteManagementHandler {
    public func listProjects() async -> [RemoteProjectSummary] { [] }
    public func deleteProject(id: String) async -> RemoteManagementResult { .notFound }
}

extension HostLogic {
    public func setRemoteManagementHandler(_ handler: (any RemoteManagementHandler)?) {
        locked { remoteManagementHandler = handler }
    }

    func handleRemoteManagement(_ route: Route, peer: HostPeer, path: String) async -> HostResponse {
        withNoStore(await remoteManagementResponse(route, peer: peer, path: path))
    }

    private func remoteManagementResponse(_ route: Route, peer: HostPeer, path: String) async -> HostResponse {
        let (device, handler) = locked { (devices[peer.stableID], remoteManagementHandler) }
        guard device != nil else { return locked { deny("not_paired", peer: peer, path: path) } }

        switch route.name {
        case "reviewWithdraw":
            let id = route.parameter
            guard Self.checkedID(id) else { return failure(HostErrors.make("bad_request", "검토 ID가 올바르지 않습니다.")) }
            let result: RemoteManagementResult
            if let handler {
                result = await handler.withdrawReview(id: id)
            } else {
                result = locked {
                    do {
                        try unpublishReview(id: id)
                        return .ok
                    } catch let err as APIErrorBody where err.error.code == "review_not_found" {
                        return .notFound
                    } catch {
                        return .failed(HostErrors.from(error).error.message)
                    }
                }
            }
            return mapRemoteResult(result, id: id, notFoundCode: "review_not_found")

        case "resourceDelete":
            let id = route.parameter
            guard Self.checkedID(id) else { return failure(HostErrors.make("bad_request", "파일 ID가 올바르지 않습니다.")) }
            let result: RemoteManagementResult
            if let handler {
                result = await handler.deleteResource(id: id)
            } else {
                result = locked {
                    do {
                        try unpublishResource(id: id)
                        return .ok
                    } catch let err as APIErrorBody where err.error.code == "resource_not_found" {
                        return .notFound
                    } catch {
                        return .failed(HostErrors.from(error).error.message)
                    }
                }
            }
            return mapRemoteResult(result, id: id, notFoundCode: "resource_not_found")

        case "buildDelete":
            let id = route.parameter
            guard Self.checkedID(id) else { return failure(HostErrors.make("bad_request", "빌드 ID가 올바르지 않습니다.")) }
            let result: RemoteManagementResult
            if let handler {
                result = await handler.deleteBuild(id: id)
            } else {
                result = locked {
                    do {
                        try unpublish(buildID: id)
                        return .ok
                    } catch let err as APIErrorBody where err.error.code == "build_not_found" {
                        return .notFound
                    } catch {
                        return .failed(HostErrors.from(error).error.message)
                    }
                }
            }
            return mapRemoteResult(result, id: id, notFoundCode: "build_not_found")

        case "appDelete":
            let bundleID = route.parameter
            guard FeedbackChecklist.isValidBundleID(bundleID) else {
                return failure(HostErrors.make("bad_request", "bundleId가 올바르지 않습니다."))
            }
            let result: RemoteAppDeleteResult
            if let handler {
                result = await handler.deleteApp(bundleID: bundleID)
            } else {
                result = locked {
                    let matching = builds.values.filter { $0.descriptor.bundleId == bundleID }.map(\.descriptor.id)
                    guard !matching.isEmpty else { return .notFound }
                    var deleted: [String] = []
                    for buildID in matching {
                        do {
                            try unpublish(buildID: buildID)
                            deleted.append(buildID)
                        } catch {
                            return .failed(HostErrors.from(error).error.message)
                        }
                    }
                    return .deleted(deleted.sorted())
                }
            }
            switch result {
            case .deleted(let ids):
                return json(DeleteAppResponse(bundleId: bundleID, deletedBuildIds: ids))
            case .notFound:
                return failure(HostErrors.make("build_not_found"))
            case .failed(let message):
                return failure(HostErrors.make("internal", message))
            }

        case "projects":
            let list = await handler?.listProjects() ?? []
            return json(RemoteProjectsResponse(projects: list))

        case "projectDelete":
            let id = route.parameter
            guard !id.isEmpty, id.utf8.count <= 128, !id.contains("/"), !id.contains("\\") else {
                return failure(HostErrors.make("bad_request", "프로젝트 ID가 올바르지 않습니다."))
            }
            let result = await handler?.deleteProject(id: id) ?? .notFound
            return mapRemoteResult(result, id: id, notFoundCode: "project_not_found")

        default:
            return failure(HostErrors.make("not_found"))
        }
    }

    private func mapRemoteResult(_ result: RemoteManagementResult, id: String, notFoundCode: String) -> HostResponse {
        switch result {
        case .ok:
            return json(DeleteItemResponse(id: id))
        case .notFound:
            return failure(HostErrors.make(notFoundCode))
        case .failed(let message):
            return failure(HostErrors.make("internal", message))
        }
    }
}
