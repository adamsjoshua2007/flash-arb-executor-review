// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";

/// Picks the RPC endpoint for fork tests: an explicit URL override, else Alchemy built from ALCHEMY_API_KEY
/// (in the repo's git-ignored .env, loaded by fork/forge.py), else a public read-only fallback.
/// The key is only ever placed inside the URL handed to forge; nothing here logs it.
library RpcUrls {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function get(string memory overrideVar, string memory alchemyNetwork, string memory publicFallback)
        internal
        view
        returns (string memory)
    {
        string memory explicitUrl = VM.envOr(overrideVar, string(""));
        if (bytes(explicitUrl).length != 0) return explicitUrl;
        string memory key = VM.envOr("ALCHEMY_API_KEY", string(""));
        if (bytes(key).length != 0) return string.concat("https://", alchemyNetwork, ".g.alchemy.com/v2/", key);
        return publicFallback;
    }
}
