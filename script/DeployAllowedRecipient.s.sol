// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Script, console} from "forge-std/Script.sol";

import {AllowedRecipientEnforcer} from "../src/enforcers/AllowedRecipientEnforcer.sol";

/// @notice 수신처 허용 목록 enforcer 배포 — `AllowedRecipientEnforcer` 1개만.
///
/// 사용 (값은 직접 넣지 말고 환경변수로):
///   forge script script/DeployAllowedRecipient.s.sol --rpc-url giwa_sepolia --broadcast \
///     --verify --verifier blockscout --verifier-url https://sepolia-explorer.giwa.io/api/
///
/// 환경변수:
///   PRIVATE_KEY   배포 키
///
/// @dev 생성자 인자가 없다. 레지스트리·토큰 주소는 위임마다 terms로 넘긴다.
///      수신처 목록은 소유자가 배포 뒤 직접 `allowRecipient`로 채운다. 배포자에게 관리 권한은 없다.
///      GIWA Sepolia(91342)가 아니면 배포하지 않는다.
contract DeployAllowedRecipient is Script {
    uint256 constant GIWA_SEPOLIA = 91342;

    error WrongChain(uint256 chainId);

    function run() external returns (AllowedRecipientEnforcer enforcer_) {
        if (block.chainid != GIWA_SEPOLIA) revert WrongChain(block.chainid);

        uint256 pk_ = vm.envUint("PRIVATE_KEY");
        console.log("chainId:                  ", block.chainid);
        console.log("deployer:                 ", vm.addr(pk_));

        vm.startBroadcast(pk_);
        enforcer_ = new AllowedRecipientEnforcer();
        vm.stopBroadcast();

        console.log("AllowedRecipientEnforcer: ", address(enforcer_));
        console.log(
            "Next: put the address in packages/delegation/src/addresses.ts (ADDR_R1.allowedRecipientEnforcer) and README."
        );
    }
}
