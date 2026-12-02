// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @dev The duty executor mock: the vault's immutable pair that OWNS the
///      live tariff (ADR-DUTY §1 — the tariff lives on the executor,
///      the safe pulls it at every settlement, Compound-style). The
///      configurable rate models the monthly reconciliation knob.
contract MockDutyExecutor {
    uint256 public dutyTariffWei;

    event TariffSet(uint256 tariff);

    function setTariff(uint256 tariff_) external {
        dutyTariffWei = tariff_;
        emit TariffSet(tariff_);
    }
}
