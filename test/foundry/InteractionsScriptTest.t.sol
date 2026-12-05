// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import { MessagingFee, MessagingReceipt } from "@layerzerolabs/oft-evm/contracts/OFTCore.sol";
import { OFTReceipt, SendParam } from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import { TestHelperOz5 } from "@layerzerolabs/test-devtools-evm-foundry/contracts/TestHelperOz5.sol";
import { TransparentUpgradeableProxy } from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

import { wXTM } from "../../contracts/wXTM.sol";
import { wXTMBridge } from "../../contracts/wXTMBridge.sol";
import { wTARI } from "../../contracts/wTARI.sol";
import { CallProxy, ExecWithAuth, Interaction_InvalidAmount, Interaction_InvalidTargetTariAddress, Interaction_NoContractCode, Interaction_SelfPeerEid, SendTokens, SetMinter, SetPeer } from "../../scripts/solidity/Interactions.s.sol";

contract RefundTrackingOFTStub {
    address public lastRefundAddress;
    uint32 public lastDstEid;
    uint256 public lastAmountLD;
    address public immutable endpointAddr;

    constructor(address _endpoint) {
        endpointAddr = _endpoint;
    }

    function endpoint() external view returns (address) {
        return endpointAddr;
    }

    function quoteSend(SendParam calldata, bool) external pure returns (uint256 nativeFee, uint256 lzTokenFee) {
        return (0.01 ether, 0);
    }

    function send(
        SendParam calldata _sendParam,
        MessagingFee calldata _fee,
        address _refundAddress
    ) external payable returns (MessagingReceipt memory msgReceipt, OFTReceipt memory oftReceipt) {
        lastDstEid = _sendParam.dstEid;
        lastAmountLD = _sendParam.amountLD;
        lastRefundAddress = _refundAddress;
        uint256 refund = msg.value / 2;
        if (refund > 0) {
            (bool ok, ) = payable(_refundAddress).call{ value: refund }("");
            require(ok, "refund failed");
        }
        msgReceipt = MessagingReceipt({ guid: bytes32(uint256(1)), nonce: 1, fee: _fee });
        oftReceipt = OFTReceipt({ amountSentLD: _sendParam.amountLD, amountReceivedLD: _sendParam.amountLD });
    }

    receive() external payable {}
}

contract MockEndpointEid {
    uint32 public immutable eid;

    constructor(uint32 _eid) {
        eid = _eid;
    }
}

contract InteractionsScriptTest is TestHelperOz5 {
    bytes32 private constant MINTER_ROLE = keccak256("MINTER_ROLE");
    bytes32 private constant HIGH_MINTER_ROLE = keccak256("HIGH_MINTER_ROLE");

    string private constant VALID_TARI_ADDRESS = "111111111111111111111111111111111111111111111";

    address private constant SEPOLIA_HIGH_MINTER = 0x64fa0cE14B9718fAF62648ab574970A3611D609f;

    uint256 private constant OPERATOR_KEY = 0xA11CE;
    address private operator;
    address private guardian;

    wXTM private wxtm;
    wXTMBridge private bridge;

    function setUp() public virtual override {
        operator = vm.addr(OPERATOR_KEY);
        guardian = makeAddr("guardian");
        vm.etch(guardian, hex"00");

        deal(operator, 100 ether);

        super.setUp();
        setUpEndpoints(2, LibraryType.UltraLightNode);

        address wxtmImpl = address(new wXTM(address(endpoints[1])));
        wxtm = wXTM(
            address(
                new TransparentUpgradeableProxy(
                    wxtmImpl,
                    operator,
                    abi.encodeCall(wXTM.initializeV1, ("WrappedXTM", "WXTM", "1", operator))
                )
            )
        );

        address bridgeImpl = address(new wXTMBridge());
        bridge = wXTMBridge(
            address(
                new TransparentUpgradeableProxy(
                    bridgeImpl,
                    operator,
                    abi.encodeCall(wXTMBridge.initialize, (address(wxtm), operator, guardian))
                )
            )
        );

        vm.startPrank(operator);
        wxtm.grantRole(MINTER_ROLE, operator);
        wxtm.mint(operator, 10_000 ether);
        vm.stopPrank();
    }

    function test_exec_with_auth_env_run_bridges_without_key_derived_nonce() public {
        ExecWithAuth script = new ExecWithAuth();

        // Only this test touches vm.setEnv so parallel Foundry test workers never race on process env
        vm.setEnv("PRIVATE_KEY", vm.toString(OPERATOR_KEY));
        vm.setEnv("WXTM_ADDRESS", vm.toString(address(wxtm)));
        vm.setEnv("BRIDGE_ADDRESS", vm.toString(address(bridge)));
        vm.setEnv("TARGET_TARI_ADDRESS", VALID_TARI_ADDRESS);
        vm.setEnv("BRIDGE_AMOUNT", vm.toString(uint256(1000 ether)));
        vm.setEnv("AUTH_SALT", vm.toString(bytes32(uint256(1))));

        uint256 beforeBal = wxtm.balanceOf(operator);
        script.run();
        assertEq(wxtm.balanceOf(operator), beforeBal - 1000 ether);

        // Must never mark keccak256(abi.encodePacked(block.timestamp, OPERATOR_KEY)) as the public nonce
        bytes32 leakedKeyNonce = keccak256(abi.encodePacked(block.timestamp, OPERATOR_KEY));
        assertFalse(wxtm.authorizationState(operator, leakedKeyNonce));

        // A second call in the same block with a distinct salt must succeed without nonce collision
        script.bridgeWithAuth(
            OPERATOR_KEY,
            address(wxtm),
            address(bridge),
            VALID_TARI_ADDRESS,
            1000 ether,
            bytes32(uint256(2))
        );
        assertEq(wxtm.balanceOf(operator), beforeBal - 2000 ether);
    }

    function test_exec_with_auth_rejects_invalid_target_tari_address_and_amount() public {
        ExecWithAuth script = new ExecWithAuth();

        vm.expectRevert(Interaction_InvalidTargetTariAddress.selector);
        script.bridgeWithAuth(
            OPERATOR_KEY,
            address(wxtm),
            address(bridge),
            "SomeTariAddress",
            1000 ether,
            bytes32(uint256(1))
        );

        vm.expectRevert(Interaction_InvalidTargetTariAddress.selector);
        script.bridgeWithAuth(
            OPERATOR_KEY,
            address(wxtm),
            address(bridge),
            "011111111111111111111111111111111111111111111",
            1000 ether,
            bytes32(uint256(1))
        );

        vm.expectRevert(Interaction_InvalidAmount.selector);
        script.bridgeWithAuth(
            OPERATOR_KEY,
            address(wxtm),
            address(bridge),
            VALID_TARI_ADDRESS,
            999 ether,
            bytes32(uint256(1))
        );
    }

    function test_exec_with_auth_strict_valid_after_compatible_with_eip3009v2_same_second() public {
        address wtariImpl = address(new wTARI(address(endpoints[1])));
        wTARI wtari = wTARI(
            address(
                new TransparentUpgradeableProxy(
                    wtariImpl,
                    operator,
                    abi.encodeCall(wTARI.initialize, ("WrappedTARI", "wTARI", "1", operator))
                )
            )
        );
        wXTMBridge strictBridge = wXTMBridge(
            address(
                new TransparentUpgradeableProxy(
                    address(new wXTMBridge()),
                    operator,
                    abi.encodeCall(wXTMBridge.initialize, (address(wtari), operator, guardian))
                )
            )
        );
        vm.startPrank(operator);
        wtari.grantRole(MINTER_ROLE, operator);
        wtari.mint(operator, 2000 ether);
        vm.stopPrank();

        vm.warp(100);
        ExecWithAuth script = new ExecWithAuth();
        script.bridgeWithAuth(
            OPERATOR_KEY,
            address(wtari),
            address(strictBridge),
            VALID_TARI_ADDRESS,
            1000 ether,
            bytes32(uint256(7))
        );
        assertEq(wtari.balanceOf(operator), 1000 ether);
    }

    function test_send_tokens_refunds_broadcaster_instead_of_script_caller() public {
        MockEndpointEid mockEp = new MockEndpointEid(40161);
        RefundTrackingOFTStub stub = new RefundTrackingOFTStub(address(mockEp));

        SendTokens script = new SendTokens();
        address recipient = makeAddr("oftRecipient");

        uint256 operatorBefore = operator.balance;
        uint256 callerBefore = address(this).balance;

        // Self-EID (40161) must revert
        vm.expectRevert(abi.encodeWithSelector(Interaction_SelfPeerEid.selector, uint32(40161)));
        script.sendOft(OPERATOR_KEY, address(stub), 40161, recipient, 0.1 ether);

        // Remote EID (40245) refunds surplus fee to operator (vm.addr(OPERATOR_KEY)), not address(this)
        script.sendOft(OPERATOR_KEY, address(stub), 40245, recipient, 0.1 ether);

        assertEq(stub.lastRefundAddress(), operator);
        assertEq(stub.lastDstEid(), 40245);
        assertEq(operator.balance, operatorBefore - 0.005 ether);
        assertEq(address(this).balance, callerBefore);
    }

    function test_set_peer_rejects_self_eid_and_sets_remote_peer() public {
        SetPeer script = new SetPeer();
        address remotePeer = makeAddr("remotePeer");

        vm.expectRevert(abi.encodeWithSelector(Interaction_SelfPeerEid.selector, uint32(1)));
        script.configurePeer(OPERATOR_KEY, address(wxtm), 1, remotePeer);

        script.configurePeer(OPERATOR_KEY, address(wxtm), 2, remotePeer);
        assertEq(wxtm.peers(2), bytes32(uint256(uint160(remotePeer))));
    }

    function test_call_proxy_reads_owner_without_private_key() public {
        CallProxy script = new CallProxy();
        assertEq(script.readOwner(address(wxtm)), operator);

        address emptyAddr = makeAddr("emptyProxy");
        vm.expectRevert(abi.encodeWithSelector(Interaction_NoContractCode.selector, emptyAddr));
        script.readOwner(emptyAddr);
    }

    function test_set_minter_rejects_codeless_grantee_and_is_idempotent() public {
        SetMinter script = new SetMinter();

        vm.expectRevert(abi.encodeWithSelector(Interaction_NoContractCode.selector, SEPOLIA_HIGH_MINTER));
        script.grantRoleToContract(OPERATOR_KEY, address(wxtm), HIGH_MINTER_ROLE, SEPOLIA_HIGH_MINTER);

        address deployedGrantee = makeAddr("deployedGrantee");
        vm.etch(deployedGrantee, hex"00");

        assertTrue(script.grantRoleToContract(OPERATOR_KEY, address(wxtm), HIGH_MINTER_ROLE, deployedGrantee));
        assertTrue(wxtm.hasRole(HIGH_MINTER_ROLE, deployedGrantee));

        // Second invocation skips duplicate RoleGranted tx
        assertFalse(script.grantRoleToContract(OPERATOR_KEY, address(wxtm), HIGH_MINTER_ROLE, deployedGrantee));
    }
}
