// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import "forge-std/Test.sol";

import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import "../contracts/evm/ERC20Custody.sol";
import "../contracts/evm/GatewayEVM.sol";
import "../contracts/evm/ZetaConnectorNonNative.sol";
import "../contracts/evm/interfaces/IGatewayEVM.sol";
import "../contracts/evm/interfaces/IERC20Custody.sol";

/// @notice A fee-on-transfer ERC20 (models USDT-with-fee-enabled, or any deflationary token).
/// @dev On every non-mint/burn transfer it takes `feeBps` of the amount, so the recipient receives
///      less than `amount`. This is standard real-world FoT behavior.
contract FeeOnTransferToken is ERC20 {
    uint256 public feeBps; // e.g. 100 = 1%
    address public feeSink = address(0xFEE5);

    constructor(uint256 _feeBps) ERC20("FeeToken", "FEE") {
        feeBps = _feeBps;
    }

    function mint(address to, uint256 amt) external {
        _mint(to, amt);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0) || to == address(0) || feeBps == 0) {
            super._update(from, to, value);
            return;
        }
        uint256 fee = (value * feeBps) / 10_000;
        super._update(from, feeSink, fee);
        super._update(from, to, value - fee);
    }
}

/// @notice Proves, on-chain, the fee-on-transfer accounting divergence in the NEW GatewayEVM deposit
///         path, and that the LEGACY ERC20Custody.deposit path did NOT have this divergence.
///
/// ZetaChain's inbound flow credits/mints ZRC20 on ZetaChain based on the `amount` field of the
/// `Deposited` event emitted by GatewayEVM. This PoC proves:
///
///     emitted Deposited.amount   >   tokens actually received by custody
///
/// The gap equals the transfer fee. Every such deposit leaves custody under-collateralized by `fee`
/// relative to what was credited on ZetaChain — a cumulative protocol shortfall realizable as fund
/// loss when the credited ZRC20 is withdrawn back to the connected chain.
contract FeeOnTransferDepositTest is Test, IGatewayEVMEvents {
    GatewayEVM gateway;
    ERC20Custody custody;
    ZetaConnectorNonNative connector;

    FeeOnTransferToken feeToken;
    address admin = address(0xA11CE);
    address tss = address(0xB0B);
    address user = address(0x1111);
    address receiverOnZeta = address(0x2222);

    RevertOptions emptyRevert;

    function setUp() public {
        GatewayEVM gImpl = new GatewayEVM();
        FeeOnTransferToken zeta = new FeeOnTransferToken(0); // throwaway zetaToken
        ERC1967Proxy gp =
            new ERC1967Proxy(address(gImpl), abi.encodeCall(GatewayEVM.initialize, (tss, address(zeta), admin)));
        gateway = GatewayEVM(payable(address(gp)));

        ERC20Custody cImpl = new ERC20Custody();
        ERC1967Proxy cp =
            new ERC1967Proxy(address(cImpl), abi.encodeCall(ERC20Custody.initialize, (address(gateway), tss, admin)));
        custody = ERC20Custody(address(cp));

        ZetaConnectorNonNative connImpl = new ZetaConnectorNonNative();
        ERC1967Proxy connp = new ERC1967Proxy(
            address(connImpl),
            abi.encodeCall(ZetaConnectorNonNative.initialize, (address(gateway), address(zeta), tss, admin))
        );
        connector = ZetaConnectorNonNative(address(connp));

        vm.startPrank(admin);
        gateway.setCustody(address(custody));
        gateway.setConnector(address(connector));
        vm.stopPrank();

        // Admin/whitelister lists a fee-on-transfer token (1% fee).
        feeToken = new FeeOnTransferToken(100);
        vm.prank(tss); // tss holds WHITELISTER_ROLE
        custody.whitelist(address(feeToken));
    }

    /// PROOF #1: GatewayEVM.deposit emits the REQUESTED amount, but custody receives strictly LESS.
    function test_deposit_overcredits_custody_for_FoT_token() public {
        uint256 amount = 1_000 ether;
        feeToken.mint(user, amount);

        vm.startPrank(user);
        feeToken.approve(address(gateway), amount);

        uint256 custodyBefore = feeToken.balanceOf(address(custody));

        // The Deposited event carries the FULL `amount` — this is the value off-chain mints against.
        vm.expectEmit(true, true, false, true, address(gateway));
        emit Deposited(user, receiverOnZeta, amount, address(feeToken), "", emptyRevert);

        gateway.deposit(receiverOnZeta, amount, address(feeToken), emptyRevert);
        vm.stopPrank();

        uint256 received = feeToken.balanceOf(address(custody)) - custodyBefore;
        uint256 fee = (amount * 100) / 10_000; // 1% = 10 ether

        assertEq(received, amount - fee, "custody received amount - fee");
        assertLt(received, amount, "custody under-collateralized vs credited amount");

        emit log_named_uint("credited on ZetaChain (event)", amount);
        emit log_named_uint("custody actually received    ", received);
        emit log_named_uint("per-deposit shortfall        ", amount - received);
    }

    /// PROOF #2 (regression): the LEGACY ERC20Custody.deposit emitted the ACTUAL received amount
    /// (balance diff), so it never over-credited. The new GatewayEVM path dropped this protection.
    function test_legacy_custody_deposit_emits_actual_received() public {
        vm.prank(admin);
        custody.setSupportsLegacy(true);

        uint256 amount = 1_000 ether;
        feeToken.mint(user, amount);
        uint256 fee = (amount * 100) / 10_000;

        vm.startPrank(user);
        feeToken.approve(address(custody), amount);

        // Legacy emits Deposited(recipient, asset, ACTUAL_RECEIVED = amount - fee, message).
        vm.expectEmit(false, true, false, true, address(custody));
        emit IERC20CustodyEvents.Deposited(
            abi.encode(receiverOnZeta), IERC20(address(feeToken)), amount - fee, ""
        );
        custody.deposit(abi.encode(receiverOnZeta), IERC20(address(feeToken)), amount, "");
        vm.stopPrank();
    }
}
