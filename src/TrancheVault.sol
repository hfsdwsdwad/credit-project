// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title TrancheVault
/// @notice Non-custodial programmable credit waterfall & covenant engine for reseller/merchant cash flows.
/// @dev Models Senior/Junior priority distributions, borrowing-base haircuts, and covenant sweeps.
contract TrancheVault {
    uint256 public constant BPS_DENOMINATOR = 10_000;

    error NotOracle();
    error NotBorrower();
    error CovenantIsBreached();
    error ExceedsBorrowingBase();
    error ZeroAmount();

    struct BorrowerTerms {
        uint256 baseAdvanceRateBps; // e.g., 5000 = 50% of 90d net cash inflows
        uint256 agedStockHaircutBps; // e.g., 1500 = 15% haircut on aged stock value
        uint256 maxAgedStockRatioBps; // e.g., 2500 = 25% max aged stock / total stock
        uint256 repaymentSplitBps; // e.g., 2500 = 25% of each payout routed to waterfall
        uint256 maxLtvBps; // e.g., 6500 = 65% max drawn / borrowingBase
        uint256 minRollingRev30d; // Minimum 30d rolling net revenue (in accounting units)
    }

    struct CashFlowAttestation {
        uint256 netCashInflows90d;
        uint256 rollingRevenue30d;
        uint256 agedInventoryValue;
        uint256 totalInventoryValue;
        uint64 timestamp;
    }

    struct WaterfallAccounting {
        uint256 seniorPrincipal;
        uint256 juniorPrincipal;
        uint256 seniorAccruedYield;
        uint256 juniorAccruedYield;
        uint256 drawnBalance;
        uint256 borrowingBase;
        bool covenantBreached;
    }

    address public immutable oracle;
    address public immutable borrower;
    BorrowerTerms public terms;
    WaterfallAccounting public state;

    event OracleUpdated(uint256 borrowingBase, uint256 currentLtvBps, bool covenantBreached, uint64 timestamp);
    event DrawRecorded(uint256 amount, uint256 newDrawnBalance);
    event SettlementProcessed(
        uint256 payoutAmount,
        uint256 repaymentPool,
        uint256 paidSeniorYield,
        uint256 paidSeniorPrincipal,
        uint256 paidJuniorYield,
        uint256 paidJuniorPrincipal,
        uint256 borrowerNetPayout
    );

    modifier onlyOracle() {
        if (msg.sender != oracle) revert NotOracle();
        _;
    }

    modifier onlyBorrower() {
        if (msg.sender != borrower) revert NotBorrower();
        _;
    }

    constructor(
        address _oracle,
        address _borrower,
        BorrowerTerms memory _terms,
        uint256 _seniorPrincipal,
        uint256 _juniorPrincipal,
        uint256 _seniorAccruedYield,
        uint256 _juniorAccruedYield,
        uint256 _initialDrawn,
        uint256 _initialBorrowingBase
    ) {
        oracle = _oracle;
        borrower = _borrower;
        terms = _terms;
        state = WaterfallAccounting({
            seniorPrincipal: _seniorPrincipal,
            juniorPrincipal: _juniorPrincipal,
            seniorAccruedYield: _seniorAccruedYield,
            juniorAccruedYield: _juniorAccruedYield,
            drawnBalance: _initialDrawn,
            borrowingBase: _initialBorrowingBase,
            covenantBreached: false
        });
    }

    /// @notice Pushes off-chain cash-flow metrics and recalculates borrowing base & covenant health.
    function submitAttestation(CashFlowAttestation calldata att) external onlyOracle {
        uint256 rawBase = (att.netCashInflows90d * terms.baseAdvanceRateBps) / BPS_DENOMINATOR;
        uint256 haircutPenalty = (att.agedInventoryValue * terms.agedStockHaircutBps) / BPS_DENOMINATOR;
        uint256 newBase = rawBase > haircutPenalty ? rawBase - haircutPenalty : 0;

        uint256 agedRatioBps =
            att.totalInventoryValue > 0 ? (att.agedInventoryValue * BPS_DENOMINATOR) / att.totalInventoryValue : 0;

        uint256 ltvBps = newBase > 0 ? (state.drawnBalance * BPS_DENOMINATOR) / newBase : BPS_DENOMINATOR;

        bool breached = (ltvBps > terms.maxLtvBps) || (att.rollingRevenue30d < terms.minRollingRev30d)
            || (agedRatioBps > terms.maxAgedStockRatioBps);

        state.borrowingBase = newBase;
        state.covenantBreached = breached;

        emit OracleUpdated(newBase, ltvBps, breached, att.timestamp);
    }

    /// @notice Records a new credit draw if covenants are healthy and borrowing base allows.
    function recordDraw(uint256 amount) external onlyBorrower {
        if (amount == 0) revert ZeroAmount();
        if (state.covenantBreached) revert CovenantIsBreached();

        uint256 maxAllowedDraw = (state.borrowingBase * terms.maxLtvBps) / BPS_DENOMINATOR;
        if (state.drawnBalance + amount > maxAllowedDraw) revert ExceedsBorrowingBase();

        state.drawnBalance += amount;
        state.seniorPrincipal += amount;

        emit DrawRecorded(amount, state.drawnBalance);
    }

    /// @notice Applies deterministic Senior -> Junior waterfall to a marketplace/payment settlement.
    function recordSettlement(uint256 payoutAmount) external onlyOracle {
        if (payoutAmount == 0) revert ZeroAmount();

        uint256 repaymentPool = (payoutAmount * terms.repaymentSplitBps) / BPS_DENOMINATOR;
        uint256 remaining = repaymentPool;

        uint256 paidSeniorYield = 0;
        uint256 paidSeniorPrincipal = 0;
        uint256 paidJuniorYield = 0;
        uint256 paidJuniorPrincipal = 0;

        // 1. Senior Yield
        if (remaining > 0 && state.seniorAccruedYield > 0) {
            paidSeniorYield = remaining < state.seniorAccruedYield ? remaining : state.seniorAccruedYield;
            state.seniorAccruedYield -= paidSeniorYield;
            remaining -= paidSeniorYield;
        }

        // 2. Senior Principal & Drawn Balance
        if (remaining > 0 && state.seniorPrincipal > 0) {
            uint256 maxSrPaydown =
                state.seniorPrincipal < state.drawnBalance ? state.seniorPrincipal : state.drawnBalance;
            paidSeniorPrincipal = remaining < maxSrPaydown ? remaining : maxSrPaydown;
            state.seniorPrincipal -= paidSeniorPrincipal;
            state.drawnBalance -= paidSeniorPrincipal;
            remaining -= paidSeniorPrincipal;
        }

        // 3 & 4. Junior Waterfall only if covenants are NOT breached (breach sweeps remaining to Senior/reserve)
        if (!state.covenantBreached) {
            if (remaining > 0 && state.juniorAccruedYield > 0) {
                paidJuniorYield = remaining < state.juniorAccruedYield ? remaining : state.juniorAccruedYield;
                state.juniorAccruedYield -= paidJuniorYield;
                remaining -= paidJuniorYield;
            }

            if (remaining > 0 && state.juniorPrincipal > 0) {
                paidJuniorPrincipal = remaining < state.juniorPrincipal ? remaining : state.juniorPrincipal;
                state.juniorPrincipal -= paidJuniorPrincipal;
                remaining -= paidJuniorPrincipal;
            }
        }

        // Any unallocated slice from the repayment pool returns to borrower operating cash
        uint256 borrowerNetPayout = (payoutAmount - repaymentPool) + remaining;

        emit SettlementProcessed(
            payoutAmount,
            repaymentPool,
            paidSeniorYield,
            paidSeniorPrincipal,
            paidJuniorYield,
            paidJuniorPrincipal,
            borrowerNetPayout
        );
    }
}
