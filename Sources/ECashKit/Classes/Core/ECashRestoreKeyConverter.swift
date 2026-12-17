import BitcoinCore
import Foundation
import HdWalletKit

class ECashRestoreKeyConverter: IRestoreKeyConverter {
    private let addressConverter: IAddressConverter
    private let purpose: Purpose

    init(addressConverter: IAddressConverter, purpose: Purpose) {
        self.addressConverter = addressConverter
        self.purpose = purpose
    }

    public func keysForApiRestore(publicKey: PublicKey) -> [String] {
        guard let address = try? addressConverter.convert(publicKey: publicKey, type: purpose.scriptType) else {
            return []
        }

        return [address.stringValue]
    }

    public func bloomFilterElements(publicKey: PublicKey) -> [Data] {
        [publicKey.hashP2pkh, publicKey.raw]
    }
}
