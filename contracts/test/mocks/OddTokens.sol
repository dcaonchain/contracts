// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @dev A share token like stETH: balances are shares x pooled / totalShares, and a transfer moves
///      floor(amount x totalShares / pooled) shares, so the receiver is usually credited a wei or two less.
contract MockShareToken {
    uint8 public constant decimals = 18;
    uint256 public totalShares = 5e24;
    uint256 public totalPooled = 6e24;
    mapping(address => uint256) public sharesOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function balanceOf(address account) public view returns (uint256) {
        return sharesOf[account] * totalPooled / totalShares;
    }

    function mint(address to, uint256 amount) external {
        uint256 shares = amount * totalShares / totalPooled;
        sharesOf[to] += shares;
        totalShares += shares;
        totalPooled += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(allowance[from][msg.sender] >= amount, "allowance");
        allowance[from][msg.sender] -= amount;
        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) private {
        uint256 shares = amount * totalShares / totalPooled;
        sharesOf[from] -= shares;
        sharesOf[to] += shares;
    }
}

/// @dev An elastic-supply token like AMPL: transfers are exact, and a rebase scales every balance.
contract MockElasticToken {
    uint8 public constant decimals = 18;
    uint256 public gonsPerFragment = 1e6;
    mapping(address => uint256) public gons;
    mapping(address => mapping(address => uint256)) public allowance;

    function balanceOf(address account) public view returns (uint256) {
        return gons[account] / gonsPerFragment;
    }

    function rebase(uint256 newGonsPerFragment) external {
        gonsPerFragment = newGonsPerFragment;
    }

    function mint(address to, uint256 amount) external {
        gons[to] += amount * gonsPerFragment;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(allowance[from][msg.sender] >= amount, "allowance");
        allowance[from][msg.sender] -= amount;
        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) private {
        uint256 moved = amount * gonsPerFragment;
        require(gons[from] >= moved, "balance");
        gons[from] -= moved;
        gons[to] += moved;
    }
}

/// @dev One ledger reachable through several token addresses, like a double-entry-point token.
contract SharedLedger {
    mapping(address => uint256) public balance;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public isEntry;

    function addEntry(address entry) external {
        isEntry[entry] = true;
    }

    function mint(address to, uint256 amount) external {
        balance[to] += amount;
    }

    function approve(address owner, address spender, uint256 amount) external {
        require(isEntry[msg.sender], "entry");
        allowance[owner][spender] = amount;
    }

    function move(address caller, address from, address to, uint256 amount, bool useAllowance) external {
        require(isEntry[msg.sender], "entry");
        if (useAllowance) {
            require(allowance[from][caller] >= amount, "allowance");
            allowance[from][caller] -= amount;
        }
        require(balance[from] >= amount, "balance");
        balance[from] -= amount;
        balance[to] += amount;
    }
}

contract LedgerEntry {
    SharedLedger public immutable ledger;
    uint8 public constant decimals = 18;

    constructor(SharedLedger ledger_) {
        ledger = ledger_;
    }

    function balanceOf(address account) external view returns (uint256) {
        return ledger.balance(account);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        ledger.approve(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        ledger.move(msg.sender, msg.sender, to, amount, false);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        ledger.move(msg.sender, from, to, amount, true);
        return true;
    }
}
