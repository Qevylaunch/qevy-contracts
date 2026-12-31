// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title QevyToken
/// @notice Fixed-supply ERC-20 token (1,000,000,000 * 10^18) deployed per Qevy pool.
///         Zero post-deploy minting. Permanent supply reduction via burn() and burnFrom().
contract QevyToken {
    uint8 public constant decimals = 18;
    uint256 public constant INITIAL_SUPPLY = 1_000_000_000 * 1e18;

    string public name;
    string public symbol;
    string public metadataURI;
    bytes32 public immutable metadataHash;
    address public immutable factory;
    address public immutable reserveVault;

    uint256 public totalSupply;
    uint256 public totalBurned;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event Burned(address indexed account, uint256 amount);

    error ZeroAddress();
    error InsufficientBalance();
    error InsufficientAllowance();
    error Unauthorized();
    error MetadataAlreadySet();

    constructor(
        string memory _name,
        string memory _symbol,
        bytes32 _metadataHash,
        address _factory,
        address _reserveVault
    ) {
        if (_factory == address(0) || _reserveVault == address(0)) revert ZeroAddress();
        name = _name;
        symbol = _symbol;
        metadataHash = _metadataHash;
        factory = _factory;
        reserveVault = _reserveVault;

        totalSupply = INITIAL_SUPPLY;
        balanceOf[_reserveVault] = INITIAL_SUPPLY;
        emit Transfer(address(0), _reserveVault, INITIAL_SUPPLY);
    }

    /// @notice One-time immutable on-chain metadata JSON / IPFS URI binding invoked by QevyFactory at launch.
    function setMetadataURI(string calldata uri) external {
        if (msg.sender != factory) revert Unauthorized();
        if (bytes(metadataURI).length != 0) revert MetadataAlreadySet();
        metadataURI = uri;
    }

    /// @notice Standard ERC-20/NFT-compatible metadata URI getter for explorers, wallets & trading terminals.
    function tokenURI() external view returns (string memory) {
        return metadataURI;
    }

    function transfer(address to, uint256 value) external returns (bool) {
        _transfer(msg.sender, to, value);
        return true;
    }

    function approve(address spender, uint256 value) external returns (bool) {
        if (spender == address(0)) revert ZeroAddress();
        allowance[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            if (allowed < value) revert InsufficientAllowance();
            unchecked {
                allowance[from][msg.sender] = allowed - value;
            }
        }
        _transfer(from, to, value);
        return true;
    }

    /// @notice Permanently burns caller's tokens and decreases totalSupply.
    function burn(uint256 amount) external {
        _burn(msg.sender, amount);
    }

    /// @notice Permanently burns tokens from `account` using allowance and decreases totalSupply.
    function burnFrom(address account, uint256 amount) external {
        uint256 allowed = allowance[account][msg.sender];
        if (allowed != type(uint256).max) {
            if (allowed < amount) revert InsufficientAllowance();
            unchecked {
                allowance[account][msg.sender] = allowed - amount;
            }
        }
        _burn(account, amount);
    }

    function _transfer(address from, address to, uint256 value) internal {
        if (to == address(0)) revert ZeroAddress();
        uint256 bal = balanceOf[from];
        if (bal < value) revert InsufficientBalance();
        unchecked {
            balanceOf[from] = bal - value;
            balanceOf[to] += value;
        }
        emit Transfer(from, to, value);
    }

    function _burn(address account, uint256 amount) internal {
        uint256 bal = balanceOf[account];
        if (bal < amount) revert InsufficientBalance();
        unchecked {
            balanceOf[account] = bal - amount;
            totalSupply -= amount;
            totalBurned += amount;
        }
        emit Transfer(account, address(0), amount);
        emit Burned(account, amount);
    }
}
