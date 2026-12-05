//
//  SpacesNavigation.swift
//  osaurus
//
//  Which board Spaces shows, and the links that open one:
//  `osaurus://home` opens Home, `osaurus://spaces/<id>` one Space. A Space
//  that no longer exists shows Home instead.
//

import Foundation

enum SpacesNavigation {
    /// `board`, or Home when it names a Space that is gone.
    static func resolve(_ board: SpaceBoard, spaces: [Space]) -> SpaceBoard {
        guard case .space(let id) = board, !spaces.contains(where: { $0.id == id }) else { return board }
        return .home
    }

    /// The board a link opens; nil when it is not a Spaces link.
    static func board(from url: URL) -> SpaceBoard? {
        guard url.scheme?.lowercased() == "osaurus" else { return nil }
        switch url.host?.lowercased() {
        case "home":
            return .home
        case "spaces":
            let id = url.pathComponents.dropFirst().first.flatMap(UUID.init(uuidString:))
            return id.map(SpaceBoard.space) ?? .home
        default:
            return nil
        }
    }

    static func url(for board: SpaceBoard) -> URL {
        switch board {
        case .home: URL(string: "osaurus://home")!
        case .space(let id): URL(string: "osaurus://spaces/\(id.uuidString.lowercased())")!
        }
    }
}
