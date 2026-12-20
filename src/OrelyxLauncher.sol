// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {OrelyxToken} from "./OrelyxToken.sol";

/* ───────────── Minimal Uniswap v4 types and interfaces (ABI-compatible) ───────────── */

/// @dev Same layout as v4-core PoolKey. Currency and IHooks are plain addresses in the ABI.
struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct SwapParams {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

interface IPoolManager {
    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick);
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (int256 delta);
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
}

interface IPositionManager {
    function nextTokenId() external view returns (uint256);
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
}

interface IAllowanceTransfer {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

interface IERC20Min {
    function balanceOf(address) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @title ORELYX Launcher
/// @notice One contract that launches ORELYX coins, guards their first blocks against snipers, holds their
/// liquidity forever and shares their trading fees with the coin's creator.
///
/// Launch, in one transaction: deploy the token, create its ETH/coin Uniswap v4 pool with this contract as
/// its hook, add the whole supply as single-sided liquidity owned by this contract, and optionally make the
/// creator's first buy.
///
/// Fees: every swap in an ORELYX pool pays a 0.9% LP fee. For the first SNIPE_SECONDS after launch, swaps
/// pay 99% instead, which makes sniping the launch unprofitable; the creator's first buy, made by this
/// contract inside the launch transaction, pays the normal 0.9%. The window is measured in seconds, not
/// blocks: on Arbitrum Orbit chains such as Robinhood Chain, block.number reports the parent chain's block. All fees accrue to the locked position and
/// anyone can call `collect` to pay them out: 85% to the coin's creator, 15% to the ORELYX treasury.
///
/// Safety: this contract has no owner and no admin functions. It has no code path that removes liquidity,
/// transfers or approves a position NFT, or changes the fee split, the fees or the treasury. Liquidity is
/// therefore locked forever and can never be rugged, by the creator, by ORELYX or by anyone.
///
/// Deployment note: as a v4 hook, this contract must be deployed (with CREATE2) to an address whose lowest
/// 14 bits are exactly BEFORE_INITIALIZE (1 << 13) | BEFORE_SWAP (1 << 7) = 0x2080.
contract OrelyxLauncher {
    /* ── Fixed configuration ── */

    IPoolManager public immutable poolManager;
    IPositionManager public immutable positionManager;
    IAllowanceTransfer public immutable permit2;
    /// @notice Receives ORELYX's 15% share of trading fees. Fixed at deployment.
    address public immutable treasury;

    uint256 public constant SUPPLY = 1_000_000_000 ether;
    /// @notice Share of collected fees paid to the coin's creator, in basis points.
    uint256 public constant CREATOR_BPS = 8500;
    /// @notice LP fee in hundredths of a bip: 9000 = 0.9%.
    uint24 public constant TRADE_FEE = 9000;
    /// @notice LP fee during the launch window: 990000 = 99%.
    uint24 public constant SNIPE_FEE = 990_000;
    /// @notice Swaps within this many seconds of launch pay SNIPE_FEE.
    uint256 public constant SNIPE_SECONDS = 6;
    /// @notice First-buy cap, so a mistyped amount cannot drain the creator's wallet.
    uint256 public constant MAX_FIRST_BUY = 1 ether;

    uint24 private constant DYNAMIC_FEE_FLAG = 0x800000;
    uint24 private constant OVERRIDE_FEE_FLAG = 0x400000;
    int24 public constant TICK_SPACING = 160;

    /* Price range, identical for every coin (coin = currency1, ETH = currency0, both 18 decimals).
       The pool opens two tick spacings above the top of the position, so the position holds coins only
       and the launch needs no ETH. sqrt prices are TickMath.getSqrtRatioAtTick of the ticks below. */
    int24 public constant TICK_LOWER = -887_200;
    int24 public constant TICK_UPPER = 200_160;
    int24 public constant TICK_START = 200_480;
    uint160 public constant SQRT_PRICE_LOWER = 4310618292;
    uint160 public constant SQRT_PRICE_UPPER = 1758253344375340410672567800568787;
    uint160 public constant SQRT_PRICE_START = 1786610230237507280217789959740164;

    /* v4-periphery action codes. */
    uint8 private constant DECREASE_LIQUIDITY = 0x01;
    uint8 private constant MINT_POSITION = 0x02;
    uint8 private constant SETTLE_PAIR = 0x0d;
    uint8 private constant TAKE_PAIR = 0x11;

    /* ── State ── */

    struct Coin {
        address creator;
        uint256 positionId;
        uint64 launchTime;
    }

    /// @notice Every coin launched here, by token address.
    mapping(address => Coin) public coins;
    /// @notice ETH that could not be pushed to a recipient; pull it with `withdraw`.
    mapping(address => uint256) public owedEth;

    /// @dev 0 = unlocked, 1 = inside a nonReentrant call. Zero by default, so it needs no constructor setup.
    uint256 private lock;

    /* ── Events ── */

    event Launched(address indexed coin, address indexed creator, uint256 positionId, string name, string symbol, uint256 firstBuyEth, uint256 firstBuyCoins);
    event FeesCollected(address indexed coin, address indexed creator, uint256 ethToCreator, uint256 coinToCreator, uint256 ethToTreasury, uint256 coinToTreasury);

    error OnlyPoolManager();
    error NotThisLauncher();
    error FirstBuyTooLarge();
    error UnknownCoin();
    error Reentrancy();

    constructor(IPoolManager poolManager_, IPositionManager positionManager_, IAllowanceTransfer permit2_, address treasury_) {
        poolManager = poolManager_;
        positionManager = positionManager_;
        permit2 = permit2_;
        treasury = treasury_;
    }

    modifier nonReentrant() {
        if (lock == 1) revert Reentrancy();
        lock = 1;
        _;
        lock = 0;
    }

    /* ───────────────────────────── Launch ───────────────────────────── */

    /// @notice Launches a coin in one transaction. Send ETH with the call to make a first buy (max 1 ETH).
    /// @return coin The new token's address.
    function launch(string calldata name, string calldata symbol) external payable nonReentrant returns (address coin) {
        if (msg.value > MAX_FIRST_BUY) revert FirstBuyTooLarge();

        // 1. Token: the whole supply is minted to this contract, which pre-approves Permit2 for it.
        coin = address(new OrelyxToken(name, symbol, SUPPLY));
        PoolKey memory key = keyFor(coin);

        // 2. Pool: ETH/coin, dynamic fee (set per swap by this hook), opened just above the position.
        poolManager.initialize(key, SQRT_PRICE_START);

        // 3. Locked position: the whole supply, owned by this contract forever.
        uint256 positionId = positionManager.nextTokenId();
        permit2.approve(coin, address(positionManager), uint160(SUPPLY), uint48(block.timestamp + 60));
        // One less than the exact value, so the amount the pool rounds up to never exceeds the supply.
        uint256 liquidity = (SUPPLY * (1 << 96)) / (SQRT_PRICE_UPPER - SQRT_PRICE_LOWER) - 1;
        bytes memory actions = abi.encodePacked(MINT_POSITION, SETTLE_PAIR);
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(key, TICK_LOWER, TICK_UPPER, liquidity, uint128(0), uint128(SUPPLY), address(this), bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1);
        positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp);

        // Rounding dust that did not fit in the position is burned, so no supply is ever left outside the pool.
        uint256 dust = IERC20Min(coin).balanceOf(address(this));
        if (dust > 0) IERC20Min(coin).transfer(0x000000000000000000000000000000000000dEaD, dust);

        coins[coin] = Coin({creator: msg.sender, positionId: positionId, launchTime: uint64(block.timestamp)});

        // 4. Optional first buy, by this contract on the creator's behalf, at the normal fee.
        uint256 bought;
        if (msg.value > 0) bought = abi.decode(poolManager.unlock(abi.encode(key, msg.value, msg.sender)), (uint256));

        emit Launched(coin, msg.sender, positionId, name, symbol, msg.value, bought);
    }

    /// @notice The pool key of an ORELYX coin.
    function keyFor(address coin) public view returns (PoolKey memory) {
        return PoolKey({currency0: address(0), currency1: coin, fee: DYNAMIC_FEE_FLAG, tickSpacing: TICK_SPACING, hooks: address(this)});
    }

    /// @dev PoolManager callback for the first buy: exact-input ETH -> coin swap, coins sent to the creator.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        (PoolKey memory key, uint256 amountIn, address recipient) = abi.decode(data, (PoolKey, uint256, address));
        int256 delta = poolManager.swap(key, SwapParams({zeroForOne: true, amountSpecified: -int256(amountIn), sqrtPriceLimitX96: 4_295_128_740}), "");
        int128 amount0 = int128(delta >> 128);
        int128 amount1 = int128(delta);
        // amount0 is negative (ETH owed to the pool), amount1 positive (coins owed to us).
        poolManager.settle{value: uint256(uint128(-amount0))}();
        poolManager.take(key.currency1, recipient, uint256(uint128(amount1)));
        // Any ETH not used by the swap (only possible if the price limit was hit) goes back to the creator.
        uint256 unused = amountIn - uint256(uint128(-amount0));
        if (unused > 0) _payEth(recipient, unused);
        return abi.encode(uint256(uint128(amount1)));
    }

    /* ───────────────────────────── Hook ───────────────────────────── */

    /// @dev Only this contract may create pools that use it as their hook.
    function beforeInitialize(address sender, PoolKey calldata, uint160) external view returns (bytes4) {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        if (sender != address(this)) revert NotThisLauncher();
        return this.beforeInitialize.selector;
    }

    /// @dev Sets each swap's LP fee: 99% in the launch window (except this contract's own first buy), else 0.9%.
    function beforeSwap(address sender, PoolKey calldata key, SwapParams calldata, bytes calldata)
        external
        view
        returns (bytes4, int256, uint24)
    {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        uint64 launchTime = coins[key.currency1].launchTime;
        bool window = launchTime != 0 && block.timestamp < launchTime + SNIPE_SECONDS;
        uint24 fee = window && sender != address(this) ? SNIPE_FEE : TRADE_FEE;
        return (this.beforeSwap.selector, 0, fee | OVERRIDE_FEE_FLAG);
    }

    /* ───────────────────────────── Fees ───────────────────────────── */

    /// @notice Collects a coin's accumulated trading fees and pays them out. Anyone can call it.
    /// @return ethFees Total ETH collected. @return coinFees Total coins collected.
    function collect(address coin) external nonReentrant returns (uint256 ethFees, uint256 coinFees) {
        Coin memory c = coins[coin];
        if (c.creator == address(0)) revert UnknownCoin();

        uint256 ethBefore = address(this).balance;
        uint256 coinBefore = IERC20Min(coin).balanceOf(address(this));

        // Decreasing by 0 liquidity settles the position's fees; TAKE_PAIR sends both currencies here.
        bytes memory actions = abi.encodePacked(DECREASE_LIQUIDITY, TAKE_PAIR);
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(c.positionId, uint256(0), uint128(0), uint128(0), bytes(""));
        params[1] = abi.encode(address(0), coin, address(this));
        positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp);

        ethFees = address(this).balance - ethBefore;
        coinFees = IERC20Min(coin).balanceOf(address(this)) - coinBefore;

        uint256 ethCreator = (ethFees * CREATOR_BPS) / 10_000;
        uint256 coinCreator = (coinFees * CREATOR_BPS) / 10_000;
        _payEth(c.creator, ethCreator);
        _payEth(treasury, ethFees - ethCreator);
        if (coinCreator > 0) require(IERC20Min(coin).transfer(c.creator, coinCreator), "coin transfer");
        if (coinFees - coinCreator > 0) require(IERC20Min(coin).transfer(treasury, coinFees - coinCreator), "coin transfer");

        emit FeesCollected(coin, c.creator, ethCreator, coinCreator, ethFees - ethCreator, coinFees - coinCreator);
    }

    /// @notice Pulls ETH that could not be sent earlier.
    function withdraw() external nonReentrant {
        uint256 amount = owedEth[msg.sender];
        owedEth[msg.sender] = 0;
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok, "eth transfer");
    }

    function _payEth(address to, uint256 amount) private {
        if (amount == 0) return;
        (bool ok,) = to.call{value: amount, gas: 50_000}("");
        if (!ok) owedEth[to] += amount;
    }

    /// @dev Receives ETH from the PoolManager / PositionManager when fees are collected.
    receive() external payable {}
}
