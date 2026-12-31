import CryptoKit
import Foundation
@testable import MixerRemote
import Testing

private let phoneName = PairedName(id: UUID(), name: "Anna’s iPhone")
private let macName = PairedName(id: UUID(), name: "Studio Mac")

private func answer(_ message: PairingMessage?) throws -> PairingMessage {
    try #require(message)
}

/// Every message as it would travel.
private func sent(_ message: PairingMessage?) throws -> PairingMessage {
    try JSONDecoder().decode(PairingMessage.self, from: JSONEncoder().encode(#require(message)))
}

@Test func bothSidesEndWithTheSameKeyAndCode() throws {
    var phone = PhonePairing(phone: phoneName), mac = MacPairing(mac: macName)
    let offer = try sent(mac.receive(sent(phone.request)))
    let number = try sent(phone.receive(offer))
    #expect(phone.secret == nil)
    let reveal = try sent(mac.receive(number))
    #expect(try phone.receive(reveal) == nil)
    let code = try #require(phone.secret?.code)
    #expect(code == mac.secret?.code)
    #expect(code.count == 6 && Int(code) != nil)
    #expect(phone.pairedMac == nil)
    let (device, reply) = try #require(mac.accept())
    _ = try phone.receive(sent(reply))
    #expect(phone.pairedMac?.key == device.key)
    #expect(phone.pairedMac?.phone == device.id)
    #expect(phone.pairedMac?.mac == macName)
    #expect(device.name == phoneName)
}

/// Someone who pairs with each side separately, and passes on whatever they can.
@Test func someoneInBetweenGetsDifferentCodes() throws {
    var matches = 0
    for _ in 0 ..< 200 {
        var phone = PhonePairing(phone: phoneName), mac = MacPairing(mac: macName)
        var toMac = PhonePairing(phone: phoneName), toPhone = MacPairing(mac: macName)
        let phoneNumber = try answer(phone.receive(answer(toPhone.receive(phone.request))))
        let ownNumber = try answer(toMac.receive(answer(mac.receive(toMac.request))))
        // It has to answer each side with the number it promised.
        _ = try phone.receive(answer(toPhone.receive(phoneNumber)))
        _ = try toMac.receive(answer(mac.receive(ownNumber)))
        if phone.secret?.code == mac.secret?.code { matches += 1 }
        #expect(phone.secret?.key != mac.secret?.key)
    }
    // By chance one in a million would.
    #expect(matches <= 1)
}

@Test func changedMessagesAreRefused() throws {
    var phone = PhonePairing(phone: phoneName), mac = MacPairing(mac: macName)
    guard case let .offer(name, key, commitment) = try answer(mac.receive(phone.request)) else {
        Issue.record("No offer")
        return
    }
    // Another name for the Mac gives the phone another promise than the one that is kept.
    let renamed = PairedName(id: name.id, name: "Someone else")
    let number = try answer(phone.receive(.offer(mac: renamed, key: key, commitment: commitment)))
    let reveal = try answer(mac.receive(number))
    #expect(throws: PairingFailure.mismatch) { try phone.receive(reveal) }

    // A number other than the promised one.
    var second = PhonePairing(phone: phoneName), other = MacPairing(mac: macName)
    _ = try second.receive(answer(other.receive(second.request)))
    #expect(throws: PairingFailure.mismatch) { try second.receive(.macNumber(Data(count: 16))) }

    // A yes from someone without the key, or before there is one.
    var third = PhonePairing(phone: phoneName)
    #expect(throws: PairingFailure.mismatch) { try third.receive(.accepted(proof: Data(count: 32))) }
    #expect(mac.accept() != nil)
    #expect(MacPairing(mac: macName).accept() == nil)
}

@Test func messagesOutOfOrderAreRefused() throws {
    var mac = MacPairing(mac: macName)
    #expect(throws: PairingFailure.mismatch) { try mac.receive(.phoneNumber(Data(count: 16))) }
    _ = try mac.receive(PhonePairing(phone: phoneName).request)
    #expect(throws: PairingFailure.mismatch) { try mac.receive(PhonePairing(phone: phoneName).request) }
    #expect(throws: PairingFailure.mismatch) { try mac.receive(.phoneNumber(Data(count: 3))) }
    #expect(throws: PairingFailure.unsupported) {
        var mac = MacPairing(mac: macName)
        _ = try mac.receive(.request(version: 99, device: phoneName, key: Data(count: 32)))
    }
}

@Test func namesFromStrangersAreCleaned() throws {
    let name = "Maria’s iPhone\n\n\u{202E}wollA\u{0007}" + String(repeating: "x", count: 100)
    let decoded = try JSONDecoder().decode(PairedName.self, from: JSONSerialization.data(withJSONObject: [
        "id": UUID().uuidString, "name": name
    ]))
    #expect(decoded.name.hasPrefix("Maria’s iPhonewollAxxx"))
    #expect(decoded.name.count == 40)
    #expect(PairedName(id: UUID(), name: "Family 👩‍👩‍👧").name == "Family 👩‍👩‍👧")
}
