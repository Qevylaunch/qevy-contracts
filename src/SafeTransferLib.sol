// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title SafeTransferLib
/// @notice Minimal, USDT0-safe ERC-20 & native OKB transfer helpers (handles empty/boolean return data).
library SafeTransferLib {
    error SafeTransferFailed();
    error SafeTransferFromFailed();
    error SafeApproveFailed();
    error SafeNativeTransferFailed();

    function safeTransfer(address token, address to, uint256 amount) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert SafeTransferFailed();
    }

    function safeTransferFrom(address token, address from, address to, uint256 amount) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0x23b872dd, from, to, amount));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert SafeTransferFromFailed();
    }

    function safeApprove(address token, address spender, uint256 amount) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0x095ea7b3, spender, amount));
        if (ok && (ret.length == 0 || abi.decode(ret, (bool)))) return;

        // Handle tokens that require resetting allowance to 0 before setting a new non-zero allowance.
        (bool resetOk, bytes memory resetRet) = token.call(abi.encodeWithSelector(0x095ea7b3, spender, uint256(0)));
        if (!resetOk || (resetRet.length != 0 && !abi.decode(resetRet, (bool)))) revert SafeApproveFailed();

        (ok, ret) = token.call(abi.encodeWithSelector(0x095ea7b3, spender, amount));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert SafeApproveFailed();
    }

    function safeTransferNative(address to, uint256 amount) internal {
        (bool ok,) = payable(to).call{value: amount}("");
        if (!ok) revert SafeNativeTransferFailed();
    }
}
