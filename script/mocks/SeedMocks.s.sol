// SPDX-License-Identifier: MIT
// solhint-disable no-console
pragma solidity ^0.8.28;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {ConsentManager} from "../../src/ConsentManager.sol";
import {DatasetRegistry} from "../../src/DatasetRegistry.sol";
import {UsageLog} from "../../src/UsageLog.sol";
import {Category} from "../../src/types/DatasetTypes.sol";

/**
 * @title SeedMocks
 * @notice Fills a deployment with demo data: 20 datasets of every category owned by 4 data owners, consents for
 *         3 companies with different purposes and expiries, a dataset update, revoked consents, a deleted dataset
 *         and, when the logger key is set, recorded data usage.
 * @dev Run it through `just seed-mocks`. The data owners only sign EIP-712 messages; the relayer key submits
 *      every BySig call and pays the gas, as the backend relayer does. Owner keys are derived from the relayer
 *      key, so they stay private and repeat across runs. Reads PRIVATE_KEY_SEPOLIA and optionally
 *      LOGGER_PRIVATE_KEY_SEPOLIA, MOCK_COMPANY_ADDR and MOCK_ADDRESSES from the environment.
 */
contract SeedMocks is Script {
    using stdJson for string;

    /**
     * @notice Dataset to register: a label the CID digest is derived from and its category.
     */
    struct MockDataset {
        string label;
        Category category;
    }

    /**
     * @notice Consent granted by the script.
     */
    struct MockConsent {
        uint256 datasetId;
        address grantee;
        bytes32 purpose;
        bool revoked;
    }

    /**
     * @notice A required address read from the addresses file is zero.
     * @dev Selector: 0x30770753
     * @param name Name of the contract.
     */
    error MissingContractAddress(string name);

    /**
     * @notice The RPC endpoint belongs to another chain than the addresses file.
     * @dev Selector: 0x711beb4a
     * @param expected Chain id from the addresses file.
     * @param actual Chain id of the RPC endpoint.
     */
    error ChainMismatch(uint256 expected, uint256 actual);

    /**
     * @notice The dataset belongs to an owner the script has no key for.
     * @dev Selector: 0xe57024de
     * @param datasetId Id of the dataset.
     * @param owner Owner of the dataset.
     */
    error UnknownOwner(uint256 datasetId, address owner);

    /**
     * @notice Number of data owners signing the messages.
     */
    uint256 internal constant OWNER_COUNT = 4;

    /**
     * @notice Number of companies receiving consents.
     */
    uint256 internal constant COMPANY_COUNT = 3;

    /**
     * @notice How long each signature stays valid.
     */
    uint256 internal constant SIGNATURE_TTL = 1 hours;

    /**
     * @notice How many consents get recorded usage.
     */
    uint256 internal constant USAGE_COUNT = 10;

    /**
     * @notice EIP-712 domain type hash.
     */
    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    /**
     * @notice Deployed DatasetRegistry.
     */
    DatasetRegistry internal datasetRegistry;

    /**
     * @notice Deployed ConsentManager.
     */
    ConsentManager internal consentManager;

    /**
     * @notice Deployed UsageLog.
     */
    UsageLog internal usageLog;

    /**
     * @notice Key that submits the BySig calls and pays the gas.
     */
    uint256 internal relayerKey;

    /**
     * @notice Key holding LOGGER_ROLE in UsageLog; zero skips usage logging.
     */
    uint256 internal loggerKey;

    /**
     * @notice Keys of the data owners.
     */
    uint256[] internal ownerKeys;

    /**
     * @notice Addresses of the companies receiving consents.
     */
    address[] internal companies;

    /**
     * @notice Purpose texts; their keccak256 hashes are the on-chain purposes.
     */
    string[] internal purposeTexts;

    /**
     * @notice Ids of the registered datasets, in registration order.
     */
    uint256[] internal datasetIds;

    /**
     * @notice Consents granted by the script, in granting order.
     */
    MockConsent[] internal consents;

    /**
     * @notice Seeds the deployment named by MOCK_ADDRESSES, by default the Sepolia one.
     */
    function run() external {
        _loadDeployment();
        _createActors();

        vm.startBroadcast(relayerKey);
        _registerDatasets();
        _updateDataset(datasetIds[2]);
        _grantConsents();
        _revokeConsent(1);
        _revokeConsent(6);
        _revokeConsent(11);
        _deleteDataset(datasetIds[datasetIds.length - 1]);
        vm.stopBroadcast();

        if (loggerKey == 0) {
            console2.log("LOGGER_PRIVATE_KEY_SEPOLIA is not set; skipping usage logging");
        } else {
            vm.startBroadcast(loggerKey);
            _logUsages();
            vm.stopBroadcast();
        }

        _printSummary();
    }

    /**
     * @notice Reads the contract addresses and keys and checks the RPC chain.
     */
    function _loadDeployment() internal {
        string memory path = vm.envOr("MOCK_ADDRESSES", string("deployments/sepolia/addresses.json"));
        string memory json = vm.readFile(path);
        uint256 chainId = json.readUint(".chainId");
        if (chainId != block.chainid) revert ChainMismatch(chainId, block.chainid);

        datasetRegistry = DatasetRegistry(_contractAddress(json, "DatasetRegistry"));
        consentManager = ConsentManager(_contractAddress(json, "ConsentManager"));
        usageLog = UsageLog(_contractAddress(json, "UsageLog"));

        relayerKey = vm.envUint("PRIVATE_KEY_SEPOLIA");
        loggerKey = vm.envOr("LOGGER_PRIVATE_KEY_SEPOLIA", uint256(0));
    }

    /**
     * @notice Derives the data owners and companies and sets the purposes.
     */
    function _createActors() internal {
        for (uint256 i = 0; i < OWNER_COUNT; ++i) {
            ownerKeys.push(_deriveKey("owner", i));
        }

        address company = vm.envOr("MOCK_COMPANY_ADDR", address(0));
        companies.push(company == address(0) ? vm.addr(_deriveKey("company", 0)) : company);
        for (uint256 i = 1; i < COMPANY_COUNT; ++i) {
            companies.push(vm.addr(_deriveKey("company", i)));
        }

        purposeTexts.push("Train customer support assistant v1");
        purposeTexts.push("Fine-tune clinical notes summarizer");
        purposeTexts.push("Evaluate fraud detection model");
        purposeTexts.push("Academic research on dataset bias");
    }

    /**
     * @notice Registers every mock dataset, spreading them over the owners.
     */
    function _registerDatasets() internal {
        MockDataset[] memory datasets = _mockDatasets();
        for (uint256 i = 0; i < datasets.length; ++i) {
            uint256 ownerKey = ownerKeys[i % OWNER_COUNT];
            address owner = vm.addr(ownerKey);
            bytes32 cidDigest = _cidDigest(datasets[i].label, 1);
            uint256 deadline = block.timestamp + SIGNATURE_TTL;
            bytes32 structHash = keccak256(
                abi.encode(
                    datasetRegistry.REGISTER_TYPEHASH(),
                    owner,
                    cidDigest,
                    datasets[i].category,
                    datasetRegistry.nonces(owner),
                    deadline
                )
            );
            bytes memory signature = _sign(ownerKey, _registryDigest(structHash));
            uint256 datasetId =
                datasetRegistry.registerDatasetBySig(owner, cidDigest, datasets[i].category, deadline, signature);
            datasetIds.push(datasetId);
            console2.log("Registered dataset", datasetId, datasets[i].label);
        }
    }

    /**
     * @notice Points a dataset to a second version of its file.
     * @param datasetId Id of the dataset.
     */
    function _updateDataset(uint256 datasetId) internal {
        uint256 ownerKey = _ownerKeyOf(datasetId);
        bytes32 cidDigest = _cidDigest(vm.toString(datasetId), 2);
        uint256 deadline = block.timestamp + SIGNATURE_TTL;
        bytes32 structHash = keccak256(
            abi.encode(
                datasetRegistry.UPDATE_TYPEHASH(),
                datasetId,
                cidDigest,
                datasetRegistry.nonces(vm.addr(ownerKey)),
                deadline
            )
        );
        datasetRegistry.updateDatasetBySig(datasetId, cidDigest, deadline, _sign(ownerKey, _registryDigest(structHash)));
        console2.log("Updated dataset", datasetId);
    }

    /**
     * @notice Grants a consent for every dataset and a second one for the first five datasets.
     */
    function _grantConsents() internal {
        uint64[4] memory lifetimes = [uint64(1 days), 30 days, 180 days, 365 days];
        for (uint256 i = 0; i < datasetIds.length; ++i) {
            _grantConsent(datasetIds[i], companies[i % COMPANY_COUNT], i % purposeTexts.length, lifetimes[i % 4]);
        }
        for (uint256 i = 0; i < 5; ++i) {
            _grantConsent(datasetIds[i], companies[(i + 1) % COMPANY_COUNT], (i + 2) % purposeTexts.length, 365 days);
        }
    }

    /**
     * @notice Grants one consent signed by the dataset owner.
     * @param datasetId Id of the dataset.
     * @param grantee Company receiving the consent.
     * @param purposeIndex Index of the purpose text.
     * @param lifetime Seconds until the consent expires.
     */
    function _grantConsent(uint256 datasetId, address grantee, uint256 purposeIndex, uint64 lifetime) internal {
        uint256 ownerKey = _ownerKeyOf(datasetId);
        bytes32 purpose = keccak256(bytes(purposeTexts[purposeIndex]));
        uint64 expiresAt = uint64(block.timestamp) + lifetime;
        uint256 deadline = block.timestamp + SIGNATURE_TTL;
        bytes32 structHash = keccak256(
            abi.encode(
                consentManager.GRANT_TYPEHASH(),
                datasetId,
                grantee,
                purpose,
                expiresAt,
                consentManager.nonces(vm.addr(ownerKey)),
                deadline
            )
        );
        consentManager.grantConsentBySig(
            datasetId, grantee, purpose, expiresAt, deadline, _sign(ownerKey, _managerDigest(structHash))
        );
        consents.push(MockConsent({datasetId: datasetId, grantee: grantee, purpose: purpose, revoked: false}));
        console2.log("Granted consent on dataset", datasetId, purposeTexts[purposeIndex]);
    }

    /**
     * @notice Revokes a consent granted earlier by the script.
     * @param index Index of the consent in `consents`.
     */
    function _revokeConsent(uint256 index) internal {
        MockConsent storage consent = consents[index];
        uint256 ownerKey = _ownerKeyOf(consent.datasetId);
        uint256 deadline = block.timestamp + SIGNATURE_TTL;
        bytes32 structHash = keccak256(
            abi.encode(
                consentManager.REVOKE_TYPEHASH(),
                consent.datasetId,
                consent.grantee,
                consent.purpose,
                consentManager.nonces(vm.addr(ownerKey)),
                deadline
            )
        );
        consentManager.revokeConsentBySig(
            consent.datasetId, consent.grantee, consent.purpose, deadline, _sign(ownerKey, _managerDigest(structHash))
        );
        consent.revoked = true;
        console2.log("Revoked consent on dataset", consent.datasetId);
    }

    /**
     * @notice Deactivates a dataset, which also invalidates its consents.
     * @param datasetId Id of the dataset.
     */
    function _deleteDataset(uint256 datasetId) internal {
        uint256 ownerKey = _ownerKeyOf(datasetId);
        uint256 deadline = block.timestamp + SIGNATURE_TTL;
        bytes32 structHash = keccak256(
            abi.encode(
                datasetRegistry.DELETE_TYPEHASH(), datasetId, datasetRegistry.nonces(vm.addr(ownerKey)), deadline
            )
        );
        datasetRegistry.deleteDatasetBySig(datasetId, deadline, _sign(ownerKey, _registryDigest(structHash)));
        console2.log("Deleted dataset", datasetId);
    }

    /**
     * @notice Records usage for the first valid consents; the first one is used twice.
     */
    function _logUsages() internal {
        uint256 logged = 0;
        for (uint256 i = 0; i < consents.length && logged < USAGE_COUNT; ++i) {
            MockConsent memory consent = consents[i];
            if (!consentManager.hasValidConsent(consent.datasetId, consent.grantee, consent.purpose)) continue;
            uint256 uses = logged == 0 ? 2 : 1;
            for (uint256 use = 0; use < uses; ++use) {
                bytes32 evidenceHash = keccak256(abi.encode("consent-ledger-mock", block.timestamp, i, use));
                usageLog.logUsage(consent.datasetId, consent.grantee, consent.purpose, evidenceHash);
                console2.log("Logged usage of dataset", consent.datasetId);
            }
            ++logged;
        }
    }

    /**
     * @notice Prints the actors and counts so the data can be found in the frontend and on Etherscan.
     */
    function _printSummary() internal view {
        console2.log("");
        console2.log("Data owners:");
        for (uint256 i = 0; i < OWNER_COUNT; ++i) {
            console2.log(" ", vm.addr(ownerKeys[i]));
        }
        console2.log("Companies:");
        for (uint256 i = 0; i < COMPANY_COUNT; ++i) {
            console2.log(" ", companies[i]);
        }
        console2.log("Datasets:", datasetIds[0], "to", datasetIds[datasetIds.length - 1]);
        console2.log("Consents granted:", consents.length);
    }

    /**
     * @notice Returns the 20 datasets to register, covering every category.
     * @return datasets Labels and categories.
     */
    function _mockDatasets() internal pure returns (MockDataset[] memory datasets) {
        datasets = new MockDataset[](20);
        datasets[0] = MockDataset("Iris flower measurements", Category.Other);
        datasets[1] = MockDataset("Heart disease patient records", Category.Medical);
        datasets[2] = MockDataset("Breast cancer diagnostic features", Category.Medical);
        datasets[3] = MockDataset("Diabetes hospital readmissions", Category.Medical);
        datasets[4] = MockDataset("Splice-junction gene sequences", Category.Genetic);
        datasets[5] = MockDataset("Handwritten digit images", Category.Biometric);
        datasets[6] = MockDataset("Bank marketing campaign results", Category.Financial);
        datasets[7] = MockDataset("Credit card default payments", Category.Financial);
        datasets[8] = MockDataset("Online retail transactions", Category.Financial);
        datasets[9] = MockDataset("Bike sharing trips", Category.Location);
        datasets[10] = MockDataset("Taxi service trajectories", Category.Location);
        datasets[11] = MockDataset("Smartphone human activity recognition", Category.Behavioral);
        datasets[12] = MockDataset("Online shoppers purchasing intention", Category.Behavioral);
        datasets[13] = MockDataset("SMS spam collection", Category.Communication);
        datasets[14] = MockDataset("Customer support conversations", Category.Communication);
        datasets[15] = MockDataset("Adult census income", Category.Demographic);
        datasets[16] = MockDataset("Employee attrition survey", Category.Employment);
        datasets[17] = MockDataset("Student performance", Category.Education);
        datasets[18] = MockDataset("Wine quality measurements", Category.Other);
        datasets[19] = MockDataset("Face recognition images", Category.Biometric);
    }

    /**
     * @notice Reads a non-zero contract address from the addresses file.
     * @param json Contents of the addresses file.
     * @param name Name of the contract.
     * @return deployed Address of the contract.
     */
    function _contractAddress(string memory json, string memory name) internal pure returns (address deployed) {
        deployed = json.readAddress(string.concat(".contracts.", name));
        if (deployed == address(0)) revert MissingContractAddress(name);
    }

    /**
     * @notice Derives a private key from the relayer key, a role and an index.
     * @param role Role of the actor, e.g. "owner".
     * @param index Index of the actor.
     * @return Private key.
     */
    function _deriveKey(string memory role, uint256 index) internal view returns (uint256) {
        return
            uint256(keccak256(abi.encode(relayerKey, "consent-ledger-mock", role, index))) % (SECP256K1_ORDER - 1) + 1;
    }

    /**
     * @notice Returns the key of the data owner of a dataset registered by the script.
     * @param datasetId Id of the dataset.
     * @return Private key of the owner.
     */
    function _ownerKeyOf(uint256 datasetId) internal view returns (uint256) {
        address owner = datasetRegistry.getOwnerOfDataset(datasetId);
        for (uint256 i = 0; i < OWNER_COUNT; ++i) {
            if (vm.addr(ownerKeys[i]) == owner) return ownerKeys[i];
        }
        revert UnknownOwner(datasetId, owner);
    }

    /**
     * @notice Builds a SHA-256 digest standing in for the IPFS CID of a dataset file.
     * @param label Label of the dataset.
     * @param version Version of the file.
     * @return CID digest.
     */
    function _cidDigest(string memory label, uint256 version) internal pure returns (bytes32) {
        return sha256(abi.encode("consent-ledger-mock", label, version));
    }

    /**
     * @notice Returns the EIP-712 digest of a DatasetRegistry message.
     * @param structHash Hash of the message.
     * @return Digest to sign.
     */
    function _registryDigest(bytes32 structHash) internal view returns (bytes32) {
        return _typedDataDigest("DatasetRegistry", address(datasetRegistry), structHash);
    }

    /**
     * @notice Returns the EIP-712 digest of a ConsentManager message.
     * @param structHash Hash of the message.
     * @return Digest to sign.
     */
    function _managerDigest(bytes32 structHash) internal view returns (bytes32) {
        return _typedDataDigest("ConsentManager", address(consentManager), structHash);
    }

    /**
     * @notice Returns the EIP-712 digest of a message for a contract with version "1".
     * @param name EIP-712 name of the contract.
     * @param verifyingContract Address of the contract.
     * @param structHash Hash of the message.
     * @return Digest to sign.
     */
    function _typedDataDigest(string memory name, address verifyingContract, bytes32 structHash)
        internal
        view
        returns (bytes32)
    {
        bytes32 domainSeparator = keccak256(
            abi.encode(DOMAIN_TYPEHASH, keccak256(bytes(name)), keccak256("1"), block.chainid, verifyingContract)
        );
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash));
    }

    /**
     * @notice Signs a digest and packs the signature as r, s, v.
     * @param key Private key.
     * @param digest Digest to sign.
     * @return Signature.
     */
    function _sign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }
}
