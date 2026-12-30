import BigInt
import BitcoinCashKit
import BitcoinCore
import Foundation
import HdWalletKit
import HsToolKit

public class Kit: AbstractKit {
    private static let name = "ECashKit"
    private static let svChainForkHeight = 556_767 // 2018 November 14
    private static let bchaChainForkHeight = 661_648 // 2020 November 15, 14:13 GMT
    private static let abcChainForkBlockHash = "0000000000000000004626ff6e3b936941d341c5932ece4357eeccac44e6d56c".reversedData!
    private static let bchaChainForkBlockHash = "000000000000000004284c9d8b2c8ff731efeaec6be50729bdc9bd07f910757d".reversedData!

    private static let legacyHeightInterval = 2016 // Default block count in difficulty change circle ( Bitcoin )
    private static let legacyTargetSpacing = 10 * 60 // Time to mining one block ( 10 min. Bitcoin )
    private static let legacyMaxTargetBits = 0x1D00_FFFF // Initially and max. target difficulty for blocks

    private static let heightInterval = 144 // Blocks count in window for calculating difficulty ( ECashKit )
    private static let targetSpacing = 10 * 60 // Time to mining one block ( 10 min. same as Bitcoin )
    private static let maxTargetBits = 0x1D00_FFFF // Initially and max. target difficulty for blocks

    public enum KitError: Error {
        /// Only P2PKH addresses can be watched: P2SH watch accounts are not supported
        case unsupportedWatchAddress
    }

    public enum NetworkType {
        case mainNet
        case testNet

        var network: INetwork {
            switch self {
            case .mainNet:
                return MainNet()
            case .testNet:
                return TestNet()
            }
        }

        var description: String {
            switch self {
            case .mainNet:
                return "mainNet"
            case .testNet:
                return "testNet"
            }
        }
    }

    public weak var delegate: BitcoinCoreDelegate? {
        didSet {
            bitcoinCore.delegate = delegate
        }
    }

    private init(extendedKey: HDExtendedKey?, watchAddressPublicKey: WatchAddressPublicKey?, publicKeySource: IHDPublicKeySource? = nil, inputSigner: ITransactionInputSigner? = nil, walletId: String, syncMode: BitcoinCore.SyncMode = .api, networkType: NetworkType = .mainNet, confirmationsThreshold: Int = 6, logger: Logger?) throws {
        let network = networkType.network
        let validScheme: String
        switch networkType {
        case .mainNet:
            validScheme = "ecash"
        case .testNet:
            validScheme = "ecashtest"
        }

        let logger = logger ?? Logger(minLogLevel: .verbose)
        let databaseFilePath = try DirectoryHelper.directoryURL(for: Kit.name).appendingPathComponent(Kit.databaseFileName(walletId: walletId, networkType: networkType, syncMode: syncMode)).path
        let storage = try GrdbStorage(databaseFilePath: databaseFilePath)
        let apiSyncStateManager = ApiSyncStateManager(storage: storage, restoreFromApi: network.syncableFromApi && syncMode != BitcoinCore.SyncMode.full)

        let blockchairApi = BlockchairApi(chainId: network.blockchairChainId, logger: logger)
        let blockchairBlockHashFetcher = BlockchairBlockHashFetcher(blockchairApi: blockchairApi)
        let apiTransactionProvider: IApiTransactionProvider = BlockchairTransactionProvider(blockchairApi: blockchairApi, blockHashFetcher: blockchairBlockHashFetcher)

        let paymentAddressParser = PaymentAddressParser(validScheme: validScheme, removeScheme: false)
        let difficultyEncoder = DifficultyEncoder()

        let blockValidatorSet = BlockValidatorSet()
        blockValidatorSet.add(blockValidator: ProofOfWorkValidator(difficultyEncoder: difficultyEncoder))

        let blockValidatorChain = BlockValidatorChain()
        let coreBlockHelper = BlockValidatorHelper(storage: storage)
        let blockHelper = BitcoinCashBlockValidatorHelper(coreBlockValidatorHelper: coreBlockHelper)

        let daaValidator = DAAValidator(encoder: difficultyEncoder, blockHelper: blockHelper, targetSpacing: Kit.targetSpacing, heightInterval: Kit.heightInterval)
        let asertValidator = ASERTValidator(encoder: difficultyEncoder)

        switch networkType {
        case .mainNet:
            blockValidatorChain.add(blockValidator: ForkValidator(concreteValidator: asertValidator, forkHeight: Kit.bchaChainForkHeight, expectedBlockHash: Kit.bchaChainForkBlockHash))
            blockValidatorChain.add(blockValidator: asertValidator)
            blockValidatorChain.add(blockValidator: ForkValidator(concreteValidator: daaValidator, forkHeight: Kit.svChainForkHeight, expectedBlockHash: Kit.abcChainForkBlockHash))
            blockValidatorChain.add(blockValidator: daaValidator)
            blockValidatorChain.add(blockValidator: LegacyDifficultyAdjustmentValidator(encoder: difficultyEncoder, blockValidatorHelper: coreBlockHelper, heightInterval: Kit.legacyHeightInterval, targetTimespan: Kit.legacyTargetSpacing * Kit.legacyHeightInterval, maxTargetBits: Kit.legacyMaxTargetBits))
            blockValidatorChain.add(blockValidator: EDAValidator(encoder: difficultyEncoder, blockHelper: blockHelper, blockMedianTimeHelper: BlockMedianTimeHelper(storage: storage), maxTargetBits: Kit.legacyMaxTargetBits))
        case .testNet: ()
            // not use test validators
        }

        blockValidatorSet.add(blockValidator: blockValidatorChain)

        let purpose: Purpose = .bip44
        let builder = BitcoinCoreBuilder(logger: logger)

        let bitcoinCore = try builder
            .set(network: network)
            .set(apiTransactionProvider: apiTransactionProvider)
            .set(checkpoint: Checkpoint.resolveCheckpoint(network: network, syncMode: syncMode, storage: storage))
            .set(apiSyncStateManager: apiSyncStateManager)
            .set(extendedKey: extendedKey)
            .set(watchAddressPublicKey: watchAddressPublicKey)
            .set(publicKeySource: publicKeySource)
            .set(inputSigner: inputSigner)
            .set(paymentAddressParser: paymentAddressParser)
            .set(walletId: walletId)
            .set(confirmationsThreshold: confirmationsThreshold)
            .set(peerSize: 10)
            .set(purpose: purpose)
            .set(syncMode: syncMode)
            .set(storage: storage)
            .set(blockValidator: blockValidatorSet)
            .build()

        super.init(bitcoinCore: bitcoinCore, network: network)

        bitcoinCore.add(restoreKeyConverter: ECashRestoreKeyConverter(addressConverter: CashBech32AddressConverter(prefix: network.bech32PrefixPattern), purpose: purpose))
    }

    @available(*, deprecated, message: "Use init(publicKeySource:inputSigner:walletId:syncMode:networkType:confirmationsThreshold:logger:), which keeps the seed out of the kit.")
    public convenience init(seed: Data, walletId: String, syncMode: BitcoinCore.SyncMode = .api, networkType: NetworkType = .mainNet, confirmationsThreshold: Int = 6, logger: Logger?) throws {
        let masterPrivateKey = HDPrivateKey(seed: seed, xPrivKey: Purpose.bip44.rawValue)

        try self.init(extendedKey: .private(key: masterPrivateKey),
                      walletId: walletId,
                      syncMode: syncMode,
                      networkType: networkType,
                      confirmationsThreshold: confirmationsThreshold,
                      logger: logger)
    }

    /// Creates the kit from an extended key. With a public account key (`m/44'/coin'/account'`) and an `inputSigner` the kit signs through
    /// the signer and never sees a private key; with a public key alone it is a watch account.
    ///
    /// Passing a private key is deprecated: use `init(publicKeySource:inputSigner:...)` in place of a master private key, and the public
    /// key with an `inputSigner` in place of an account private key. When both a private key and an `inputSigner` are given, the signer signs.
    public convenience init(extendedKey: HDExtendedKey, inputSigner: ITransactionInputSigner? = nil, walletId: String, syncMode: BitcoinCore.SyncMode = .api, networkType: NetworkType = .mainNet, confirmationsThreshold: Int = 6, logger: Logger?) throws {
        let network = networkType.network
        try self.init(extendedKey: extendedKey, watchAddressPublicKey: nil,
                      inputSigner: inputSigner,
                      walletId: walletId,
                      syncMode: syncMode,
                      networkType: networkType,
                      confirmationsThreshold: confirmationsThreshold,
                      logger: logger)

        // extending BitcoinCore
        let bech32AddressConverter = CashBech32AddressConverter(prefix: network.bech32PrefixPattern)
        bitcoinCore.prepend(addressConverter: bech32AddressConverter)
    }

    /// Creates the kit of a wallet whose private keys stay outside the kit. `publicKeySource` supplies the account public keys
    /// `m/44'/coin'/account'`, where `coin` is the coin type of `networkType` (899 on MainNet, 1 on TestNet); the key of account 0
    /// must be available now. `inputSigner` signs the inputs of outgoing transactions; without it the kit cannot send.
    /// For the same wallet and parameters it opens the same database as `init(seed:)`.
    public convenience init(publicKeySource: IHDPublicKeySource, inputSigner: ITransactionInputSigner?, walletId: String, syncMode: BitcoinCore.SyncMode = .api, networkType: NetworkType = .mainNet, confirmationsThreshold: Int = 6, logger: Logger?) throws {
        let network = networkType.network
        try self.init(extendedKey: nil, watchAddressPublicKey: nil,
                      publicKeySource: publicKeySource,
                      inputSigner: inputSigner,
                      walletId: walletId,
                      syncMode: syncMode,
                      networkType: networkType,
                      confirmationsThreshold: confirmationsThreshold,
                      logger: logger)

        // extending BitcoinCore
        let bech32AddressConverter = CashBech32AddressConverter(prefix: network.bech32PrefixPattern)
        bitcoinCore.prepend(addressConverter: bech32AddressConverter)
    }

    public convenience init(watchAddress: String, walletId: String, syncMode: BitcoinCore.SyncMode = .api, networkType: NetworkType = .mainNet, confirmationsThreshold: Int = 6, logger: Logger?) throws {
        let network = networkType.network
        let base58AddressConverter = Base58AddressConverter(addressVersion: network.pubKeyHash, addressScriptVersion: network.scriptHash)
        let bech32AddressConverter = CashBech32AddressConverter(prefix: network.bech32PrefixPattern)
        let parserChain = AddressConverterChain()
        parserChain.prepend(addressConverter: base58AddressConverter)
        parserChain.prepend(addressConverter: bech32AddressConverter)

        let address = try parserChain.convert(address: watchAddress)
        guard address.scriptType == .p2pkh, address.lockingScriptPayload.count == 20 else {
            throw KitError.unsupportedWatchAddress
        }

        let publicKey = try WatchAddressPublicKey(data: address.lockingScriptPayload, scriptType: address.scriptType)

        try self.init(extendedKey: nil, watchAddressPublicKey: publicKey,
                      walletId: walletId,
                      syncMode: syncMode,
                      networkType: networkType,
                      confirmationsThreshold: confirmationsThreshold,
                      logger: logger)

        bitcoinCore.prepend(addressConverter: bech32AddressConverter)
    }
}

extension Kit {
    public static func clear(exceptFor walletIdsToExclude: [String] = []) throws {
        try DirectoryHelper.removeAll(inDirectory: Kit.name, except: walletIdsToExclude)
    }

    private static func databaseFileName(walletId: String, networkType: NetworkType, syncMode: BitcoinCore.SyncMode) -> String {
        "\(walletId)-\(networkType.description)-\(syncMode)"
    }
    
    private static func addressConverter(network: INetwork) -> AddressConverterChain {
        let addressConverter = AddressConverterChain()
        addressConverter.prepend(addressConverter: CashBech32AddressConverter(prefix: network.bech32PrefixPattern))

        return addressConverter
    }

    @available(*, deprecated, message: "Use firstAddress(accountPublicKey:networkType:), which keeps the seed out of the kit.")
    public static func firstAddress(seed: Data, networkType: NetworkType) throws -> Address {
        let network = networkType.network

        return try BitcoinCore.firstAddress(
            seed: seed,
            purpose: Purpose.bip44,
            network: network,
            addressCoverter: addressConverter(network: network)
        )
    }
    
    /// The first receive address (`0/0`) below the account public key `m/44'/coin'/account'`.
    /// A key of another level is refused with `BitcoinCoreBuilder.BuildError.notSupported`, as the initializers refuse it.
    public static func firstAddress(accountPublicKey: HDPublicKey, networkType: NetworkType) throws -> Address {
        let extendedKey = HDExtendedKey.public(key: accountPublicKey)
        guard extendedKey.derivedType == .account else {
            throw BitcoinCoreBuilder.BuildError.notSupported
        }

        return try firstAddress(extendedKey: extendedKey, networkType: networkType)
    }

    public static func firstAddress(extendedKey: HDExtendedKey, networkType: NetworkType) throws -> Address {
        let network = networkType.network
        
        return try BitcoinCore.firstAddress(
            extendedKey: extendedKey,
            purpose: Purpose.bip44,
            network: network,
            addressCoverter: addressConverter(network: network)
        )
    }
}
