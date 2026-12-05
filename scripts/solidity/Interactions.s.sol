// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { Script, console } from "forge-std/Script.sol";

import { OFTReceipt, SendParam } from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import { OptionsBuilder } from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import { MessagingFee, MessagingReceipt } from "@layerzerolabs/oft-evm/contracts/OFTCore.sol";

interface ILayerZeroEndpointV2 {
    function eid() external view returns (uint32);
}

interface IwXTM {
    function mint(address _to, uint256 _amount) external;
    function approve(address _spender, uint256 _amount) external;
    function burn(uint256 _amount) external;
    function owner() external view returns (address);
    function transferOwnership(address _newOwner) external;
    function setPeer(uint32 _eid, bytes32 _peer) external;
    function endpoint() external view returns (ILayerZeroEndpointV2);
    function quoteSend(
        SendParam calldata _sendParam,
        bool _payInLzToken
    ) external view returns (uint256 nativeFee, uint256 lzTokenFee);
    function send(
        SendParam calldata _sendParam,
        MessagingFee calldata _fee,
        address _refundAddress
    ) external payable returns (MessagingReceipt memory, OFTReceipt memory);
    function grantRole(bytes32 role, address account) external;
    function hasRole(bytes32 role, address account) external view returns (bool);
    function authorizationState(address authorizer, bytes32 nonce) external view returns (bool);
    function RECEIVE_WITH_AUTHORIZATION_TYPEHASH() external view returns (bytes32);
    function eip712Domain()
        external
        view
        returns (
            bytes1 fields,
            string memory name,
            string memory version,
            uint256 chainId,
            address verifyingContract,
            bytes32 salt,
            uint256[] memory extensions
        );
}

interface IwXTMBridge {
    function bridgeToTariWithAuthorization(
        string memory targetTariAddress,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 authNonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;
}

error Interaction_ZeroAddress();
error Interaction_NoContractCode(address target);
error Interaction_SelfPeerEid(uint32 eid);
error Interaction_InvalidAmount();
error Interaction_InvalidTargetTariAddress();
error Interaction_AuthorizationNonceUsed(bytes32 nonce);

// The default Sepolia addresses below are the SEC-65 stack (deployments/sepolia-testnet). Its admin is the dev admin
// Safe, so the admin-only scripts (SetMinter, SetPeer) revert from a PRIVATE_KEY account: send those calls through
// the infra repo's `dev-safe.mjs exec admin` instead.

/** @dev Grants minter roles to specified contract addresses */
contract SetMinter is Script {
    bytes32 private constant HIGH_MINTER_ROLE = keccak256("HIGH_MINTER_ROLE");

    function run() external {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address proxyAddress = vm.envOr("TARGET_PROXY", address(0x311967e953927A5db78832819Ec8eb8f09999128));
        address grantee = vm.envOr("GRANTEE_ADDRESS", address(0x64fa0cE14B9718fAF62648ab574970A3611D609f));
        bytes32 role = vm.envOr("ROLE", HIGH_MINTER_ROLE);
        grantRoleToContract(deployerKey, proxyAddress, role, grantee);
    }

    function grantRoleToContract(
        uint256 deployerKey,
        address proxyAddress,
        bytes32 role,
        address grantee
    ) public returns (bool granted) {
        if (proxyAddress == address(0) || grantee == address(0)) revert Interaction_ZeroAddress();
        if (proxyAddress.code.length == 0) revert Interaction_NoContractCode(proxyAddress);
        if (grantee.code.length == 0) revert Interaction_NoContractCode(grantee);

        IwXTM proxy = IwXTM(proxyAddress);
        if (proxy.hasRole(role, grantee)) {
            console.log("Role already held by grantee:", grantee);
            return false;
        }

        vm.startBroadcast(deployerKey);
        proxy.grantRole(role, grantee);
        vm.stopBroadcast();
        return true;
    }
}

/** @dev Read-only inspection script for wXTM proxy owner (does not require PRIVATE_KEY or broadcast a transaction) */
contract CallProxy is Script {
    function run() external view {
        address proxyAddress = vm.envOr("WXTM_ADDRESS", address(0x680E2DAe47cD59980aEeD18b2e8F4A195A6b3704));
        readOwner(proxyAddress);
    }

    function readOwner(address proxyAddress) public view returns (address currentOwner) {
        if (proxyAddress == address(0)) revert Interaction_ZeroAddress();
        if (proxyAddress.code.length == 0) revert Interaction_NoContractCode(proxyAddress);

        currentOwner = IwXTM(proxyAddress).owner();
        console.log("Current owner:", currentOwner);
    }
}

/** @dev Sets peer addresses for LayerZero OFT cross-chain communication */
contract SetPeer is Script {
    function run() external {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address proxyAddress = vm.envOr("WXTM_ADDRESS", address(0x680E2DAe47cD59980aEeD18b2e8F4A195A6b3704));
        uint32 dstEid = uint32(vm.envOr("DST_EID", uint256(40245))); // Base Sepolia
        address peerAddress = vm.envAddress("PEER_ADDRESS");
        configurePeer(deployerKey, proxyAddress, dstEid, peerAddress);
    }

    function configurePeer(uint256 deployerKey, address proxyAddress, uint32 dstEid, address peerAddress) public {
        if (proxyAddress == address(0) || peerAddress == address(0)) revert Interaction_ZeroAddress();
        if (proxyAddress.code.length == 0) revert Interaction_NoContractCode(proxyAddress);

        IwXTM proxy = IwXTM(proxyAddress);
        uint32 localEid = proxy.endpoint().eid();
        if (dstEid == 0 || dstEid == localEid) revert Interaction_SelfPeerEid(dstEid);

        vm.startBroadcast(deployerKey);
        proxy.setPeer(dstEid, bytes32(uint256(uint160(peerAddress))));
        vm.stopBroadcast();
    }
}

/** @dev Sends tokens between two blockchains using LayerZero OFT */
contract SendTokens is Script {
    using OptionsBuilder for bytes;

    function run() external {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address broadcaster = vm.addr(deployerKey);
        address proxyAddress = vm.envOr("WXTM_ADDRESS", address(0x680E2DAe47cD59980aEeD18b2e8F4A195A6b3704));
        uint32 dstEid = uint32(vm.envOr("DST_EID", uint256(40245))); // Base Sepolia
        address recipient = vm.envOr("RECIPIENT_ADDRESS", broadcaster);
        uint256 wXTMToSend = vm.envOr("SEND_AMOUNT", uint256(0.1 ether));
        sendOft(deployerKey, proxyAddress, dstEid, recipient, wXTMToSend);
    }

    function sendOft(
        uint256 deployerKey,
        address proxyAddress,
        uint32 dstEid,
        address recipient,
        uint256 wXTMToSend
    ) public {
        if (proxyAddress == address(0) || recipient == address(0)) revert Interaction_ZeroAddress();
        if (proxyAddress.code.length == 0) revert Interaction_NoContractCode(proxyAddress);
        if (wXTMToSend == 0) revert Interaction_InvalidAmount();

        IwXTM proxy = IwXTM(proxyAddress);
        SendParam memory sendParam = _buildSendParam(proxy, dstEid, recipient, wXTMToSend);

        (uint256 nativeFee, uint256 lzTokenFee) = proxy.quoteSend(sendParam, false);
        console.log("Estimated native fee: %s", nativeFee);

        MessagingFee memory fee = MessagingFee({ nativeFee: nativeFee, lzTokenFee: lzTokenFee });
        address payable broadcaster = payable(vm.addr(deployerKey));

        vm.startBroadcast(deployerKey);
        // Refund excess native fee to the broadcaster (vm.addr(deployerKey)), not msg.sender (Foundry DEFAULT_SENDER)
        proxy.send{ value: nativeFee }(sendParam, fee, broadcaster);
        vm.stopBroadcast();
    }

    function _buildSendParam(
        IwXTM proxy,
        uint32 dstEid,
        address recipient,
        uint256 wXTMToSend
    ) private view returns (SendParam memory) {
        uint32 localEid = proxy.endpoint().eid();
        if (dstEid == 0 || dstEid == localEid) revert Interaction_SelfPeerEid(dstEid);

        bytes memory options = OptionsBuilder.newOptions().addExecutorLzReceiveOption(200_000, 0);
        return
            SendParam({
                dstEid: dstEid,
                to: bytes32(uint256(uint160(recipient))),
                amountLD: wXTMToSend,
                minAmountLD: wXTMToSend,
                extraOptions: options,
                composeMsg: "",
                oftCmd: ""
            });
    }
}

/** @dev Bridges wXTM tokens to Tari using EIP-3009 authorization (calls `bridgeToTariWithAuthorization`) */
contract ExecWithAuth is Script {
    uint256 private constant TARI_UNIT = 1e12;
    uint256 private constant MIN_TARGET_TARI_ADDRESS_LENGTH = 45;
    uint256 private constant MAX_TARGET_TARI_ADDRESS_LENGTH = 443;

    struct AuthParams {
        address wXTMAddress;
        address bridgeAddress;
        address authorizer;
        string targetTariAddress;
        uint256 value;
        uint256 validAfter;
        uint256 validBefore;
        bytes32 authNonce;
    }

    function run() external {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address wXTMAddress = vm.envOr("WXTM_ADDRESS", address(0xfD36fA88bb3feA8D1264fc89d70723b6a2B56958));
        address bridgeAddress = vm.envOr("BRIDGE_ADDRESS", address(0x810be828EFA687667B289C488A57a7B48Fb4523E));
        string memory targetTariAddress = vm.envString("TARGET_TARI_ADDRESS");
        uint256 value = vm.envOr("BRIDGE_AMOUNT", uint256(1000 ether));
        bytes32 authSalt = vm.envOr("AUTH_SALT", bytes32(vm.randomUint()));
        bridgeWithAuth(deployerKey, wXTMAddress, bridgeAddress, targetTariAddress, value, authSalt);
    }

    function bridgeWithAuth(
        uint256 deployerKey,
        address wXTMAddress,
        address bridgeAddress,
        string memory targetTariAddress,
        uint256 value,
        bytes32 authSalt
    ) public {
        AuthParams memory params = _prepareAuthParams(
            vm.addr(deployerKey),
            wXTMAddress,
            bridgeAddress,
            targetTariAddress,
            value,
            authSalt
        );
        bytes32 digest = _buildReceiveDigest(IwXTM(params.wXTMAddress), params);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(deployerKey, digest);

        console.log("Bridging wXTM to Tari address: ", params.value, params.targetTariAddress);
        console.log("Valid after: ", params.validAfter);
        console.log("Valid before: ", params.validBefore);

        vm.startBroadcast(deployerKey);
        IwXTMBridge(params.bridgeAddress).bridgeToTariWithAuthorization(
            params.targetTariAddress,
            params.value,
            params.validAfter,
            params.validBefore,
            params.authNonce,
            v,
            r,
            s
        );
        vm.stopBroadcast();

        console.log("Bridge transaction completed successfully");
    }

    function _prepareAuthParams(
        address authorizer,
        address wXTMAddress,
        address bridgeAddress,
        string memory targetTariAddress,
        uint256 value,
        bytes32 authSalt
    ) private view returns (AuthParams memory params) {
        if (wXTMAddress == address(0) || bridgeAddress == address(0)) revert Interaction_ZeroAddress();
        if (wXTMAddress.code.length == 0) revert Interaction_NoContractCode(wXTMAddress);
        if (bridgeAddress.code.length == 0) revert Interaction_NoContractCode(bridgeAddress);
        if (value < 1000 ether || value % TARI_UNIT != 0) revert Interaction_InvalidAmount();
        if (!_isValidBase58TariAddress(targetTariAddress)) revert Interaction_InvalidTargetTariAddress();

        params.wXTMAddress = wXTMAddress;
        params.bridgeAddress = bridgeAddress;
        params.authorizer = authorizer;
        params.targetTariAddress = targetTariAddress;
        params.value = value;
        // validAfter = 0 satisfies both wXTM (validAfter <= block.timestamp) and EIP-3009 strict (< block.timestamp)
        params.validAfter = 0;
        params.validBefore = block.timestamp + 1 hours;
        // Derive nonce without private-key material so public calldata/events never expose H(timestamp || PRIVATE_KEY)
        params.authNonce = keccak256(
            abi.encode(
                "TARI_BRIDGE_AUTH_V1",
                block.chainid,
                wXTMAddress,
                bridgeAddress,
                authorizer,
                targetTariAddress,
                value,
                params.validBefore,
                authSalt
            )
        );
        if (IwXTM(wXTMAddress).authorizationState(authorizer, params.authNonce)) {
            revert Interaction_AuthorizationNonceUsed(params.authNonce);
        }
    }

    function _buildReceiveDigest(IwXTM wxtm, AuthParams memory params) private view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                wxtm.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(),
                params.authorizer,
                params.bridgeAddress,
                params.value,
                params.validAfter,
                params.validBefore,
                params.authNonce
            )
        );
        (, string memory name, string memory version, uint256 chainId, address verifyingContract, , ) = wxtm
            .eip712Domain();
        bytes32 domainSeparator = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256(bytes(version)),
                chainId,
                verifyingContract
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash));
    }

    function _isValidBase58TariAddress(string memory targetTariAddress) private pure returns (bool) {
        bytes memory b = bytes(targetTariAddress);
        if (b.length < MIN_TARGET_TARI_ADDRESS_LENGTH || b.length > MAX_TARGET_TARI_ADDRESS_LENGTH) {
            return false;
        }
        for (uint256 i = 0; i < b.length; i++) {
            bytes1 c = b[i];
            bool isBase58 = (c >= "1" && c <= "9") ||
                (c >= "A" && c <= "Z" && c != "I" && c != "O") ||
                (c >= "a" && c <= "z" && c != "l");
            if (!isBase58) return false;
        }
        return true;
    }
}
