import BitcoinCore
import ECashKit
import HdWalletKit
import HsCryptoKit
import XCTest

final class ExternalSignerTests: XCTestCase {
    private static let words = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about".components(separatedBy: " ")
    private static let directoryName = "ECashKit"

    private var walletIds = [String]()

    override func tearDown() {
        // only the files of this test's wallets; the directory can hold databases of other tests
        if let directory = try? DirectoryHelper.directoryURL(for: Self.directoryName), let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for url in urls where walletIds.contains(where: { url.lastPathComponent.contains($0) }) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        walletIds = []

        super.tearDown()
    }

    private func seed() throws -> Data {
        try XCTUnwrap(Mnemonic.seed(mnemonic: Self.words))
    }

    private func wallet(networkType: Kit.NetworkType) throws -> HDWallet {
        // the coin types of the kit's networks; the version bytes only matter for serialized keys
        let coinType: UInt32
        switch networkType {
        case .mainNet: coinType = 899
        case .testNet: coinType = 1
        }

        return try HDWallet(seed: seed(), coinType: coinType, xPrivKey: 0x0488_ADE4, purpose: .bip44)
    }

    private func newWalletId() -> String {
        let walletId = UUID().uuidString
        walletIds.append(walletId)
        return walletId
    }

    private func databaseFiles(walletId: String) throws -> Set<String> {
        let urls = try FileManager.default.contentsOfDirectory(at: DirectoryHelper.directoryURL(for: Self.directoryName), includingPropertiesForKeys: nil)
        // the write-ahead log and shared memory files of the same database are not databases of their own
        return Set(urls.map(\.lastPathComponent).filter { $0.contains(walletId) && !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") })
    }

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// The deprecated synchronous entry point: in an async function the compiler picks the async overload.
    private func signSynchronously(_ kit: Kit, params: SendParameters) throws -> FullTransaction {
        try kit.signedTransaction(params: params)
    }

    private func seedKit(walletId: String, networkType: Kit.NetworkType = .mainNet) throws -> Kit {
        try Kit(seed: seed(), walletId: walletId, networkType: networkType, logger: nil)
    }

    /// Stores a transaction that pays to the kit's next receive and change keys, so the kit has two outputs to spend without a network.
    private func fund(kit: Kit, walletId: String) throws {
        let receiveKey = try kit.receivePublicKey()
        let changeKey = try kit.changePublicKey()

        let outputs = [receiveKey, changeKey].enumerated().map { index, publicKey in
            Output(
                withValue: 150_000 - index * 70000, index: index,
                lockingScript: OpCode.p2pkhStart + OpCode.push(publicKey.hashP2pkh) + OpCode.p2pkhFinish,
                type: .p2pkh, lockingScriptPayload: publicKey.hashP2pkh, publicKey: publicKey
            )
        }

        // an outgoing relayed transaction is spendable without a block
        let header = Transaction(version: 1, lockTime: 0, timestamp: 1_700_000_000)
        header.isMine = true
        header.isOutgoing = true
        header.status = .relayed

        let databaseFileName = try XCTUnwrap(databaseFiles(walletId: walletId).first)
        let storage = try GrdbStorage(databaseFilePath: DirectoryHelper.directoryURL(for: Self.directoryName).appendingPathComponent(databaseFileName).path)
        try storage.add(transaction: FullTransaction(header: header, inputs: [], outputs: outputs))
    }

    private func sendParameters() -> SendParameters {
        // more than the larger output, so both are spent; deterministic order of inputs and outputs
        SendParameters(address: "ecash:qqf6qtfvljvj5cfpzkmldg93rjfq53khvuwzzyhse2", value: 200_000, feeRate: 3, sortType: .bip69, senderPay: true, rbfEnabled: false)
    }

    /// Opens one wallet's database with a kit that holds the private keys and with a kit that signs through `signer`, and compares what they sign.
    private func assertSignsIdentically(
        walletId: String, signer: KeyBackedSigner,
        privateKeyKit: Kit, externalKit: () throws -> Kit, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try fund(kit: privateKeyKit, walletId: walletId)
        let filesBefore = try databaseFiles(walletId: walletId)

        let externalKit = try externalKit()

        // the second kit opened the database of the first one: no new file, and it sees the stored outputs
        XCTAssertEqual(filesBefore.count, 1, file: file, line: line)
        XCTAssertEqual(try databaseFiles(walletId: walletId), filesBefore, file: file, line: line)
        XCTAssertEqual(try externalKit.unspentOutputs(filters: UtxoFilters()).count, 2, file: file, line: line)
        XCTAssertEqual(externalKit.receiveAddress(), privateKeyKit.receiveAddress(), file: file, line: line)

        let expected = try signSynchronously(privateKeyKit, params: sendParameters())
        let actual = try await externalKit.signedTransaction(params: sendParameters())

        XCTAssertEqual(expected.inputs.count, 2, file: file, line: line)
        XCTAssertEqual(
            hex(TransactionSerializer.serialize(transaction: actual)), hex(TransactionSerializer.serialize(transaction: expected)),
            file: file, line: line
        )

        // one call for the transaction, a request per input, signed with the eCash (fork id) sighash through ECDSA
        XCTAssertEqual(signer.calls.count, 1, file: file, line: line)
        let requests = signer.calls.first ?? []
        XCTAssertEqual(requests.count, 2, file: file, line: line)
        XCTAssertTrue(requests.allSatisfy { $0.scheme == .ecdsa && $0.account == 0 && $0.index == 0 && $0.digest.count == 32 }, file: file, line: line)
        XCTAssertEqual(Set(requests.map(\.external)), [true, false], file: file, line: line)

        // a kit with an external signer cannot sign synchronously
        XCTAssertThrowsError(try signSynchronously(externalKit, params: sendParameters()), file: file, line: line) { error in
            XCTAssertEqual(error as? BitcoinCore.SendError, .asyncSignerRequired, file: file, line: line)
        }
    }

    func testAddressesMatchSeedInitializerOnFixedVectors() throws {
        // first receive addresses of the test mnemonic, computed apart from the kits: m/44'/899'/0'/0/0 and m/44'/1'/0'/0/0
        let vectors: [(networkType: Kit.NetworkType, first: String)] = [
            (.mainNet, "ecash:qpluxjhhlxfjwsymf9nmctvsdrwzwygadsh2pq0ang"),
            (.testNet, "ecashtest:qqaz6s295ncfs53m86qj0uw6sl8u2kuw0yl0jzuzg9"),
        ]

        for vector in vectors {
            let wallet = try wallet(networkType: vector.networkType)
            let source = PublicKeySourceStub(wallet: wallet)

            let seedKit = try seedKit(walletId: newWalletId(), networkType: vector.networkType)
            let sourceKit = try Kit(publicKeySource: source, inputSigner: nil, walletId: newWalletId(), networkType: vector.networkType, logger: nil)

            XCTAssertEqual(sourceKit.receiveAddress(), vector.first)
            XCTAssertEqual(sourceKit.receiveAddress(), seedKit.receiveAddress())
            XCTAssertEqual(try sourceKit.changePublicKey().raw, try seedKit.changePublicKey().raw)

            // receive and change keys of the first accounts, beyond the stored gap too
            for path in ["0/0/0", "0/0/19", "0/0/250", "0/1/0", "0/1/7", "1/0/0", "1/1/3", "2/0/11"] {
                XCTAssertEqual(try sourceKit.publicKey(byPath: path).raw, try seedKit.publicKey(byPath: path).raw, path)
            }

            let accountPublicKey = try wallet.privateKey(account: 0).publicKey()
            let firstAddress = try Kit.firstAddress(accountPublicKey: accountPublicKey, networkType: vector.networkType).stringValue
            XCTAssertEqual(firstAddress, vector.first)
            XCTAssertEqual(firstAddress, try Kit.firstAddress(seed: seed(), networkType: vector.networkType).stringValue)
        }

        // a key that is not at the account level has no first address
        let chainPublicKey = try wallet(networkType: .mainNet).privateKey(account: 0).publicKey().derived(at: 0)
        XCTAssertThrowsError(try Kit.firstAddress(accountPublicKey: chainPublicKey, networkType: .mainNet)) { error in
            XCTAssertEqual(error as? BitcoinCoreBuilder.BuildError, .notSupported)
        }

        // keys of other positions on MainNet, computed apart from the kits: m/44'/899'/0'/1/0 and m/44'/899'/1'/0/0
        let sourceKit = try Kit(publicKeySource: PublicKeySourceStub(wallet: wallet(networkType: .mainNet)), inputSigner: nil, walletId: newWalletId(), logger: nil)
        XCTAssertEqual(hex(try sourceKit.publicKey(byPath: "0/1/0").raw), "02e444e28a5c3f24e03ae92ac3222e880dc0f5c9649b0c572e0e173f6ebf70470f")
        XCTAssertEqual(hex(try sourceKit.publicKey(byPath: "1/0/0").raw), "026a40ea687a89377885af20ccfd9d20cc4e51ff696a734e5df3553a2a7821a2e5")
    }

    func testPublicKeySourceKitOpensSeedDatabaseAndSignsIdentically() async throws {
        let walletId = newWalletId()
        let wallet = try wallet(networkType: .mainNet)
        let signer = KeyBackedSigner { request in
            try wallet.privateKey(account: request.account, index: request.index, chain: request.external ? .external : .internal).raw
        }

        try await assertSignsIdentically(
            walletId: walletId, signer: signer,
            privateKeyKit: try seedKit(walletId: walletId),
            externalKit: { try Kit(publicKeySource: PublicKeySourceStub(wallet: wallet), inputSigner: signer, walletId: walletId, logger: nil) }
        )
    }

    func testAccountPublicKeyWithSignerOpensAccountKeyDatabaseAndSignsIdentically() async throws {
        let walletId = newWalletId()
        let accountPrivateKey = try wallet(networkType: .mainNet).privateKey(account: 0)
        let accountWallet = HDAccountWallet(privateKey: accountPrivateKey)
        let signer = KeyBackedSigner { request in
            try accountWallet.privateKey(index: request.index, chain: request.external ? .external : .internal).raw
        }

        try await assertSignsIdentically(
            walletId: walletId, signer: signer,
            privateKeyKit: try Kit(extendedKey: .private(key: accountPrivateKey), walletId: walletId, logger: nil),
            externalKit: { try Kit(extendedKey: .public(key: accountPrivateKey.publicKey()), inputSigner: signer, walletId: walletId, logger: nil) }
        )
    }
}

private final class PublicKeySourceStub: IHDPublicKeySource, @unchecked Sendable {
    private let wallet: HDWallet

    init(wallet: HDWallet) {
        self.wallet = wallet
    }

    func accountPublicKey(account: Int) -> HDPublicKey? {
        try? wallet.privateKey(account: account).publicKey()
    }

    func requestAccountPublicKey(account _: Int) {}
}

private final class KeyBackedSigner: ITransactionInputSigner, @unchecked Sendable {
    enum SignError: Error { case wrongPublicKey }

    private let privateKey: (InputSigningRequest) throws -> Data
    private(set) var calls = [[InputSigningRequest]]()

    init(privateKey: @escaping (InputSigningRequest) throws -> Data) {
        self.privateKey = privateKey
    }

    func sign(_ requests: [InputSigningRequest]) async throws -> [Data] {
        calls.append(requests)

        return try requests.map { request in
            let privateKey = try privateKey(request)

            guard Crypto.publicKey(privateKey: privateKey, compressed: true) == request.publicKey else {
                throw SignError.wrongPublicKey
            }

            return try Crypto.sign(data: request.digest, privateKey: privateKey, compact: true)
        }
    }
}
