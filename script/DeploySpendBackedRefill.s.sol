// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Script, console} from "forge-std/Script.sol";

import {SpendBackedRefillEnforcer} from "../src/enforcers/SpendBackedRefillEnforcer.sol";

/// @notice 지출 증명 기반 충전 enforcer 배포 — `SpendBackedRefillEnforcer` 1개만.
///
/// 사용 (값은 직접 넣지 말고 환경변수로):
///   forge script script/DeploySpendBackedRefill.s.sol --rpc-url giwa_sepolia --broadcast \
///     --verify --verifier blockscout --verifier-url https://sepolia-explorer.giwa.io/api/
///
/// 환경변수:
///   PRIVATE_KEY   배포 키
///
/// @dev 생성자 인자가 없다. 게이트·레지스트리·토큰·장부 주소는 위임마다 terms로 넘긴다.
///      GIWA Sepolia(91342)가 아니면 배포하지 않는다.
contract DeploySpendBackedRefill is Script {
    uint256 constant GIWA_SEPOLIA = 91342;

    error WrongChain(uint256 chainId);

    function run() external returns (SpendBackedRefillEnforcer enforcer_) {
        if (block.chainid != GIWA_SEPOLIA) revert WrongChain(block.chainid);

        uint256 pk_ = vm.envUint("PRIVATE_KEY");
        console.log("chainId:                   ", block.chainid);
        console.log("deployer:                  ", vm.addr(pk_));

        vm.startBroadcast(pk_);
        enforcer_ = new SpendBackedRefillEnforcer();
        vm.stopBroadcast();

        console.log("SpendBackedRefillEnforcer: ", address(enforcer_));
        console.log(
            "Next: put the address in packages/delegation/src/addresses.ts (ADDR_F1.spendBackedRefillEnforcer) and README."
        );
    }
}
