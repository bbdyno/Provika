//
//  PendingLaunchAction.swift
//  Provika
//
//  Created by bbdyno on 4/19/26.
//

import Foundation
import SwiftUI

// 외부 트리거(위젯·액션 버튼·단축어)가 앱을 깨웠을 때 수행할 작업.
// userPreferred 는 "Provika 카메라"처럼 동작이 정해지지 않은 진입점용이며, 앱이 설정값으로 해석한다.
enum LaunchRequest: Equatable, Sendable {
    case startVideo
    case capturePhoto
    case userPreferred
}

/// 각 외부 실행 요청에 고유 `UUID`와 발생 시각을 부여해 연속 트리거 누락을 막고 만료된 요청(15초 초과)의 오발사를 차단한다.
struct PendingLaunchTicket: Equatable, Sendable {
    static let expirationInterval: TimeInterval = 15

    let id: UUID
    let action: LaunchRequest
    let requestedAt: Date

    init(id: UUID = UUID(), action: LaunchRequest, requestedAt: Date = Date()) {
        self.id = id
        self.action = action
        self.requestedAt = requestedAt
    }

    func isExpired(at now: Date = Date(), maxAge: TimeInterval = Self.expirationInterval) -> Bool {
        now.timeIntervalSince(requestedAt) > maxAge
    }
}

@Observable
final class PendingLaunchAction {
    static let shared = PendingLaunchAction()

    private(set) var ticket: PendingLaunchTicket?

    var request: LaunchRequest? {
        get {
            guard let ticket, !ticket.isExpired() else { return nil }
            return ticket.action
        }
        set {
            if let newValue {
                ticket = PendingLaunchTicket(action: newValue)
            } else {
                ticket = nil
            }
        }
    }

    init() {}

    @discardableResult
    func submit(_ action: LaunchRequest, now: Date = Date()) -> PendingLaunchTicket {
        let newTicket = PendingLaunchTicket(action: action, requestedAt: now)
        ticket = newTicket
        return newTicket
    }

    func purgeIfExpired(now: Date = Date(), maxAge: TimeInterval = PendingLaunchTicket.expirationInterval) {
        if let ticket, ticket.isExpired(at: now, maxAge: maxAge) {
            self.ticket = nil
        }
    }

    func consumeValidRequest(
        now: Date = Date(),
        maxAge: TimeInterval = PendingLaunchTicket.expirationInterval
    ) -> LaunchRequest? {
        guard let current = ticket else { return nil }
        ticket = nil
        guard !current.isExpired(at: now, maxAge: maxAge) else { return nil }
        return current.action
    }
}
