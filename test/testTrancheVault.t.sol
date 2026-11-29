// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {TrancheVault} from "../src/TrancheVault.sol";

contract TrancheVaultTest is Test {
    TrancheVault vault;
    address oracle = address(0x1111);
    address borrower = address(0x2222);

    function setUp() public {
        TrancheVault.BorrowerTerms memory terms = TrancheVault.BorrowerTerms({
            baseAdvanceRateBps: 5000,
            agedStockHaircutBps: 1500,
            maxAgedStockRatioBps: 2500,
            repaymentSplitBps: 2500,
            maxLtvBps: 6500,
            minRollingRev30d: 8000
        });

        vault = new TrancheVault(oracle, borrower, terms, 7000, 2000, 250, 120, 7000, 14700);
    }

    function testHealthySettlement() public {
        vm.prank(oracle);
        vault.recordSettlement(1800);

        (
            uint256 seniorPrincipal,
            uint256 juniorPrincipal,
            uint256 seniorAccruedYield,
            uint256 juniorAccruedYield,
            uint256 drawnBalance,,
            bool covenantBreached
        ) = vault.state();

        assertEq(seniorAccruedYield, 0);
        assertEq(seniorPrincipal, 6800);
        assertEq(drawnBalance, 6800);
        assertEq(juniorPrincipal, 2000);
        assertEq(juniorAccruedYield, 120);
        assertFalse(covenantBreached);
    }

    function testBreachBlocksDrawAndSweepsToSenior() public {
        TrancheVault.CashFlowAttestation memory stressed = TrancheVault.CashFlowAttestation({
            netCashInflows90d: 22000,
            rollingRevenue30d: 6400,
            agedInventoryValue: 6500,
            totalInventoryValue: 18000,
            timestamp: 100
        });

        vm.prank(oracle);
        vault.submitAttestation(stressed);

        vm.prank(borrower);
        vm.expectRevert(TrancheVault.CovenantIsBreached.selector);
        vault.recordDraw(500);

        vm.prank(oracle);
        vault.recordSettlement(950);

        (,, uint256 seniorAccruedYield, uint256 juniorAccruedYield,,, bool covenantBreached) = vault.state();
        assertTrue(covenantBreached);
        assertEq(seniorAccruedYield, 13);
        assertEq(juniorAccruedYield, 120);
    }
}
