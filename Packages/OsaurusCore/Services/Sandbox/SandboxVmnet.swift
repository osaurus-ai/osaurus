//
//  SandboxVmnet.swift
//  osaurus
//
//  The sandbox VM's vmnet network, owned by Osaurus rather than by
//  Containerization's `VmnetNetwork`.
//
//  `vmnet_network_create` reserves the network's subnet for as long as
//  the returned `vmnet_network_ref` lives, and a second create on a range
//  still reserved, even by this process, fails with `vmnet_return_t` 1001.
//  `VmnetNetwork` never releases its ref, so a pinned Subnet could start
//  only once per launch. `SandboxVmnet` releases the ref when it is
//  dropped, and `SandboxVmnetSlot` decides when that happens. Drop this
//  type once `VmnetNetwork` releases its ref:
//  https://github.com/apple/containerization/issues/1049
//

#if os(macOS)

    import Containerization
    import ContainerizationExtras
    import Foundation
    import vmnet

    /// What a boot asks vmnet for. Two boots with the same request can
    /// share one reservation.
    struct SandboxVmnetRequest: Hashable, Sendable, CustomStringConvertible {
        enum Mode: String, Sendable {
            /// NAT to the outside (an open pod).
            case shared
            /// Gateway only; the egress proxy is the way out (a filtered pod).
            case hostOnly
        }

        let mode: Mode
        /// `nil` lets vmnet pick a free range.
        let subnet: SandboxNetworkSubnet?

        var description: String { "\(mode.rawValue) \(subnet?.description ?? "automatic")" }
    }

    /// `vmnet_network_create` (or its configuration) failed with `status`.
    struct SandboxVmnetError: Error, Equatable, CustomStringConvertible {
        let status: UInt32

        static let failure: UInt32 = 1001
        static let invalidAccess: UInt32 = 1005
        static let sharingServiceBusy: UInt32 = 1009

        /// A range that a just-stopped VM still holds, or a busy sharing
        /// service, can clear within moments; other statuses won't.
        var isTransient: Bool { status == Self.failure || status == Self.sharingServiceBusy }

        var description: String { "vmnet network create failed with status \(status)" }

        /// Why a pinned `subnet` was refused, for `SandboxError.networkSubnet`.
        /// `hostNetworks` are this Mac's networks at the time of the failure.
        static func reason(
            status: UInt32, subnet: SandboxNetworkSubnet, hostNetworks: [SandboxNetworkSubnet]
        ) -> String {
            switch status {
            case failure:
                let overlaps = SandboxNetworkSubnet.overlaps(subnet, with: hostNetworks)
                if !overlaps.isEmpty {
                    return L(
                        "It overlaps \(overlaps.map(\.description).joined(separator: ", ")) on this Mac."
                    )
                }
                return L(
                    "macOS reports the range is in use, either by another app's virtual machine or by a sandbox that only just stopped. Try again in a moment."
                )
            case sharingServiceBusy:
                return L("macOS network sharing is busy. Try again in a moment.")
            case invalidAccess:
                return L("macOS denied Osaurus access to virtual networking.")
            default:
                return L("macOS couldn't create the network (vmnet status \(String(status))).")
            }
        }
    }

    protocol SandboxVmnetReservation: AnyObject, Sendable {
        var request: SandboxVmnetRequest { get }
    }

    /// Holds at most one vmnet reservation. The sandbox keeps it across an
    /// in-place restart, so the range can't be lost between stop and boot,
    /// and releases it when the VM really stops.
    struct SandboxVmnetSlot<Reservation: SandboxVmnetReservation>: Sendable {
        private(set) var held: Reservation?

        init() {}

        /// The held reservation when it was made for `request`. Otherwise
        /// drops it, so a create on the same range doesn't collide with it.
        mutating func reuse(for request: SandboxVmnetRequest) -> Reservation? {
            if let held, held.request == request { return held }
            held = nil
            return nil
        }

        mutating func hold(_ reservation: Reservation) { held = reservation }

        mutating func release() { held = nil }

        /// Create a reservation for `request`. A pinned range refused with a
        /// transient status is retried until `window` elapses: a VM that
        /// just stopped can hold its range for a moment. Automatic is not
        /// retried, since vmnet picks whatever range is free.
        static func create(
            _ request: SandboxVmnetRequest,
            retryingFor window: Duration = .seconds(3),
            interval: Duration = .milliseconds(250),
            make: @Sendable (SandboxVmnetRequest) throws -> Reservation
        ) async throws -> Reservation {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: window)
            while true {
                do {
                    return try make(request)
                } catch let error as SandboxVmnetError {
                    guard request.subnet != nil, error.isTransient, clock.now.advanced(by: interval) < deadline
                    else { throw error }
                }
                try await Task.sleep(for: interval)
            }
        }
    }

    /// One vmnet network reservation. Releasing the last reference to this
    /// object releases the reservation; the VM's network attachment keeps
    /// its own reference while the VM runs.
    final class SandboxVmnet: SandboxVmnetReservation, @unchecked Sendable {
        let request: SandboxVmnetRequest
        /// The range vmnet reserved: the pinned one, or the one it picked.
        let subnet: SandboxNetworkSubnet
        // Immutable; only passed to vmnet and Virtualization.
        private let reference: vmnet_network_ref

        /// The host side of the bridge, where the guest's DNS and the
        /// egress proxy live.
        var gateway: String { subnet.gateway }

        /// The pod's own address: the first after the gateway, the one
        /// Containerization's allocator hands out first.
        var podAddress: String { SandboxNetworkSubnet.dotted(subnet.network &+ 2) }

        @available(macOS 26, *)
        init(request: SandboxVmnetRequest) throws {
            var status: vmnet_return_t = .VMNET_FAILURE
            guard let config = vmnet_network_configuration_create(Self.mode(request.mode), &status) else {
                throw SandboxVmnetError(status: status.rawValue)
            }
            defer { Self.release(config) }
            // Addresses are static (`podInterface`), as in Containerization.
            vmnet_network_configuration_disable_dhcp(config)
            if let pinned = request.subnet {
                var gateway = in_addr(s_addr: (pinned.network &+ 1).bigEndian)
                var mask = in_addr(s_addr: pinned.mask.bigEndian)
                let set = vmnet_network_configuration_set_ipv4_subnet(config, &gateway, &mask)
                guard set == .VMNET_SUCCESS else { throw SandboxVmnetError(status: set.rawValue) }
            }
            guard let reference = vmnet_network_create(config, &status), status == .VMNET_SUCCESS else {
                throw SandboxVmnetError(status: status.rawValue)
            }
            var address = in_addr()
            var mask = in_addr()
            vmnet_network_get_ipv4_subnet(reference, &address, &mask)
            guard
                let subnet = SandboxNetworkSubnet(
                    address: UInt32(bigEndian: address.s_addr),
                    prefix: UInt32(bigEndian: mask.s_addr).nonzeroBitCount
                )
            else {
                Self.release(reference)
                throw SandboxVmnetError(status: SandboxVmnetError.failure)
            }
            self.request = request
            self.subnet = subnet
            self.reference = reference
        }

        deinit { Self.release(reference) }

        /// The pod's single interface on this network.
        @available(macOS 26, *)
        func podInterface() throws -> any Containerization.Interface {
            VmnetNetwork.Interface(
                reference: reference,
                ipv4Address: try CIDRv4("\(podAddress)/\(subnet.prefix)"),
                ipv4Gateway: try IPv4Address(gateway)
            )
        }

        @available(macOS 26, *)
        private static func mode(_ mode: SandboxVmnetRequest.Mode) -> operating_modes_t {
            switch mode {
            case .shared: .VMNET_SHARED_MODE
            case .hostOnly: .VMNET_HOST_MODE
            }
        }

        /// `CFRelease` for the vmnet objects, which Swift imports as opaque
        /// pointers and so never manages.
        private static func release(_ pointer: OpaquePointer) {
            Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(pointer)).release()
        }
    }

#endif
