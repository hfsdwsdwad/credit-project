from dataclasses import dataclass


@dataclass
class BorrowerState:
    borrower_id: str
    tier: str  # "LOW_BUFFER", "STANDARD_BUFFER", "HIGH_BUFFER"
    min_net_profit_per_flip: float
    target_hold_days: int
    max_aged_stock_ratio: float
    base_advance_rate: float  # e.g., 0.50 = 50% of net cash inflows
    aged_stock_haircut: float  # e.g., 0.15 = 15% haircut on aged stock value
    repayment_split: float  # e.g., 0.25 = 25% of each payout goes to waterfall
    max_ltv: float  # e.g., 0.65 = 65%
    min_rolling_rev_30d: float

    # Live / simulated metrics
    net_cash_inflows_90d: float
    rolling_revenue_30d: float
    avg_hold_days: float
    aged_inventory_value: float
    total_inventory_value: float
    drawn_balance: float
    covenant_breached: bool = False


@dataclass
class WaterfallState:
    senior_principal: float
    junior_principal: float
    senior_accrued_yield: float
    junior_accrued_yield: float


def evaluate_covenants(b: BorrowerState) -> tuple[float, float, bool]:
    aged_ratio = (
        (b.aged_inventory_value / b.total_inventory_value)
        if b.total_inventory_value > 0
        else 0.0
    )
    raw_base = b.net_cash_inflows_90d * b.base_advance_rate
    haircut_penalty = b.aged_inventory_value * b.aged_stock_haircut
    borrowing_base = max(0.0, raw_base - haircut_penalty)

    ltv = (b.drawn_balance / borrowing_base) if borrowing_base > 0 else 1.0
    breached = (
        (ltv > b.max_ltv)
        or (b.rolling_revenue_30d < b.min_rolling_rev_30d)
        or (aged_ratio > b.max_aged_stock_ratio)
    )
    b.covenant_breached = breached
    return borrowing_base, ltv, breached


def apply_settlement_waterfall(
    payout_amount: float, b: BorrowerState, w: WaterfallState
) -> dict[str, float]:
    repayment_pool = round(payout_amount * b.repayment_split, 2)
    borrower_net_payout = round(payout_amount - repayment_pool, 2)
    remaining = repayment_pool

    paid_senior_yield = 0.0
    paid_senior_principal = 0.0
    paid_junior_yield = 0.0
    paid_junior_principal = 0.0

    # 1. Senior Yield first
    amt = min(remaining, w.senior_accrued_yield)
    w.senior_accrued_yield -= amt
    paid_senior_yield += amt
    remaining -= amt

    # 2. Senior Principal / Drawn Balance next
    amt = min(remaining, w.senior_principal, b.drawn_balance)
    w.senior_principal -= amt
    b.drawn_balance -= amt
    paid_senior_principal += amt
    remaining -= amt

    # Covenant breach sweeps remaining cash to Senior (blocks Junior & Borrower excess)
    if not b.covenant_breached:
        # 3. Junior Yield
        amt = min(remaining, w.junior_accrued_yield)
        w.junior_accrued_yield -= amt
        paid_junior_yield += amt
        remaining -= amt

        # 4. Junior Principal
        amt = min(remaining, w.junior_principal)
        w.junior_principal -= amt
        paid_junior_principal += amt
        remaining -= amt

    # Any leftover cash goes back to borrower operating cash
    borrower_excess_return = round(remaining, 2)
    borrower_net_payout = round(borrower_net_payout + borrower_excess_return, 2)

    return {
        "payout": round(payout_amount, 2),
        "repayment_pool": repayment_pool,
        "paid_senior_yield": round(paid_senior_yield, 2),
        "paid_senior_principal": round(paid_senior_principal, 2),
        "paid_junior_yield": round(paid_junior_yield, 2),
        "paid_junior_principal": round(paid_junior_principal, 2),
        "borrower_net_payout": borrower_net_payout,
    }


def run_scenario(title: str, borrower: BorrowerState, waterfall: WaterfallState, payouts: list[float]):
    print(f"=== {title} ===")
    for idx, payout in enumerate(payouts, start=1):
        # Simulate gradual rolling 30d revenue & cash inflow updates per settlement
        borrower.rolling_revenue_30d = round(borrower.rolling_revenue_30d * 0.92 + payout * 0.65, 2)
        base, ltv, breached = evaluate_covenants(borrower)
        dist = apply_settlement_waterfall(payout, borrower, waterfall)
        print(
            f"Payout #{idx} (${payout:,.2f}) | Base: ${base:,.2f} | LTV: {ltv:.1%} | "
            f"Breach: {breached} -> SrY: ${dist['paid_senior_yield']:.2f}, "
            f"SrP: ${dist['paid_senior_principal']:.2f}, JrY: ${dist['paid_junior_yield']:.2f}, "
            f"JrP: ${dist['paid_junior_principal']:.2f}, BorrowerNet: ${dist['borrower_net_payout']:.2f}"
        )
    print()


if __name__ == "__main__":
    # Scenario A: Healthy turnover
    healthy_borrower = BorrowerState(
        borrower_id="flipper_014",
        tier="STANDARD_BUFFER",
        min_net_profit_per_flip=45.0,
        target_hold_days=21,
        max_aged_stock_ratio=0.25,
        base_advance_rate=0.50,
        aged_stock_haircut=0.15,
        repayment_split=0.25,
        max_ltv=0.65,
        min_rolling_rev_30d=8000.0,
        net_cash_inflows_90d=30000.0,
        rolling_revenue_30d=9500.0,
        avg_hold_days=16,
        aged_inventory_value=2000.0,
        total_inventory_value=14000.0,
        drawn_balance=7000.0,
    )
    healthy_waterfall = WaterfallState(
        senior_principal=7000.0,
        junior_principal=2000.0,
        senior_accrued_yield=250.0,
        junior_accrued_yield=120.0,
    )
    run_scenario(
        "Scenario A: Healthy Turnover",
        healthy_borrower,
        healthy_waterfall,
        payouts=[1800.0, 2100.0, 1650.0, 2250.0],
    )

    # Scenario B: Crowded drop slowdown + aged stock pressure
    crowded_borrower = BorrowerState(
        borrower_id="flipper_014",
        tier="STANDARD_BUFFER",
        min_net_profit_per_flip=45.0,
        target_hold_days=21,
        max_aged_stock_ratio=0.25,
        base_advance_rate=0.50,
        aged_stock_haircut=0.15,
        repayment_split=0.25,
        max_ltv=0.65,
        min_rolling_rev_30d=8000.0,
        net_cash_inflows_90d=22000.0,
        rolling_revenue_30d=6400.0,
        avg_hold_days=34,
        aged_inventory_value=6500.0,
        total_inventory_value=18000.0,
        drawn_balance=7500.0,
    )
    crowded_waterfall = WaterfallState(
        senior_principal=7500.0,
        junior_principal=2000.0,
        senior_accrued_yield=300.0,
        junior_accrued_yield=150.0,
    )
    run_scenario(
        "Scenario B: Crowded Drop / Slow Sell-Through",
        crowded_borrower,
        crowded_waterfall,
        payouts=[950.0, 800.0, 1100.0, 900.0],
    )
    