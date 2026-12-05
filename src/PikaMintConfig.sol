// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice The ranges a new launch's parameters must fall in (需求 3.11.1 参数总表). The requirement's ranges are the
///         hard limits (`PikaMintConfig.HARD_*`); the platform may only narrow them, for launches created afterwards.
struct Bounds {
    uint256 minOpenPriceE18;
    uint256 maxOpenPriceE18;
    /// @notice 起始门槛 lower end (30%～100%).
    uint16 minThresholdBps;
    /// @notice 国库份额 upper end (both modes) and 登阶门票's lower end.
    uint16 maxTreasuryBps;
    uint16 minStairTreasuryBps;
    /// @notice Buy and sell tax upper end (0%～5% each).
    uint16 maxTaxBps;
    /// @notice 基础票量 upper end (0～1,000).
    uint32 maxBaseTickets;
    /// @notice 底池额度比例 (1%～50%).
    uint16 minPoolQuotaBps;
    uint16 maxPoolQuotaBps;
    /// @notice 起始票价 (5～50 USDT).
    uint256 minTicketPrice;
    uint256 maxTicketPrice;
    /// @notice 每轮张数 (100～1,000,000). The lower end keeps the round count, and with it the floor and the ticket
    ///         price, which grow by a step per round, within reach of what the tickets cost (review 2026-12-05).
    uint32 minTicketsPerRound;
    uint32 maxTicketsPerRound;
    /// @notice 票价每轮涨幅 (≤ 20%) and 底价每轮涨幅 (≤ 10%).
    uint16 maxTicketStepBps;
    uint16 maxFloorStepBps;
    /// @notice 涨停 (15%～30%).
    uint16 minLimitUpBps;
    uint16 maxLimitUpBps;
    /// @notice α (0～50%).
    uint16 maxAlphaBps;
    /// @notice 每钱包累计上限 (10～1,000).
    uint32 minWalletCap;
    uint32 maxWalletCap;
}

/// @notice Platform-level settings of the Mint mode (design §3, §9). Owned by the platform treasury Safe. None of them
///         can touch a launch's funds: the signer only decides who may contribute to a seed and each wallet's daily
///         tickets (bounded by the launch's own rules on-chain; refunds and claims never need it), the platform
///         recipient only receives the platform's 20% of treasury shares and the 0.3% trade fee, the bounds only
///         narrow what new launches may choose, and the OpenFour presets listed here are the only ones whose launches
///         the factory accepts (Four.meme lists the Mint preset after our deployment).
contract PikaMintConfig {
    uint256 public constant HARD_MIN_OPEN_PRICE_E18 = 1e14; // 0.0001 USDT per token
    uint256 public constant HARD_MAX_OPEN_PRICE_E18 = 1e21; // 1,000 USDT per token
    uint16 public constant HARD_MIN_THRESHOLD_BPS = 3000;
    uint16 public constant HARD_MAX_TREASURY_BPS = 3000;
    uint16 public constant HARD_MIN_STAIR_TREASURY_BPS = 500;
    uint16 public constant HARD_MAX_TAX_BPS = 500;
    uint32 public constant HARD_MAX_BASE_TICKETS = 1000;
    uint16 public constant HARD_MIN_POOL_QUOTA_BPS = 100;
    uint16 public constant HARD_MAX_POOL_QUOTA_BPS = 3000; // 1%～30% (R23-23, 2026-11-29; was 50%)
    uint256 public constant HARD_MIN_TICKET_PRICE = 5e18;
    uint256 public constant HARD_MAX_TICKET_PRICE = 50e18;
    uint32 public constant HARD_MIN_TICKETS_PER_ROUND = 100;
    uint32 public constant HARD_MAX_TICKETS_PER_ROUND = 1_000_000;
    uint16 public constant HARD_MAX_TICKET_STEP_BPS = 2000;
    uint16 public constant HARD_MAX_FLOOR_STEP_BPS = 1000;
    uint16 public constant HARD_MIN_LIMIT_UP_BPS = 1500;
    uint16 public constant HARD_MAX_LIMIT_UP_BPS = 3000;
    uint16 public constant HARD_MAX_ALPHA_BPS = 5000;
    uint32 public constant HARD_MIN_WALLET_CAP = 10;
    uint32 public constant HARD_MAX_WALLET_CAP = 1000;

    address public owner;
    address public pendingOwner;
    /// @notice Signs each wallet's daily ticket quota (门票任务、邀请、参与资格 are checked by the server).
    address public signer;
    /// @notice Receives the platform fee: 20% of every treasury share, in quote.
    address public platformRecipient;
    /// @notice Stops new launches; launches already created are not affected.
    bool public creationPaused;
    /// @notice OpenFour presets of the Mint mode: the factory validates and launches tokens of these only.
    mapping(uint256 presetId => bool) public presetAllowed;
    Bounds private _bounds;

    error Unauthorized();
    error ZeroAddress();
    error OutsideHardLimits();

    event OwnershipTransferStarted(address indexed owner, address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event SignerSet(address indexed signer);
    event PlatformRecipientSet(address indexed recipient);
    event CreationPausedSet(bool paused);
    event PresetSet(uint256 indexed presetId, bool allowed);
    event BoundsSet(Bounds bounds);

    constructor(address owner_, address signer_, address platformRecipient_) {
        if (owner_ == address(0) || signer_ == address(0) || platformRecipient_ == address(0)) revert ZeroAddress();
        owner = owner_;
        signer = signer_;
        platformRecipient = platformRecipient_;
        emit OwnershipTransferred(address(0), owner_);
        emit SignerSet(signer_);
        emit PlatformRecipientSet(platformRecipient_);
        _setBounds(hardLimits());
    }

    /// @notice The requirement's ranges, the widest bounds there can be.
    function hardLimits() public pure returns (Bounds memory) {
        return Bounds({
            minOpenPriceE18: HARD_MIN_OPEN_PRICE_E18,
            maxOpenPriceE18: HARD_MAX_OPEN_PRICE_E18,
            minThresholdBps: HARD_MIN_THRESHOLD_BPS,
            maxTreasuryBps: HARD_MAX_TREASURY_BPS,
            minStairTreasuryBps: HARD_MIN_STAIR_TREASURY_BPS,
            maxTaxBps: HARD_MAX_TAX_BPS,
            maxBaseTickets: HARD_MAX_BASE_TICKETS,
            minPoolQuotaBps: HARD_MIN_POOL_QUOTA_BPS,
            maxPoolQuotaBps: HARD_MAX_POOL_QUOTA_BPS,
            minTicketPrice: HARD_MIN_TICKET_PRICE,
            maxTicketPrice: HARD_MAX_TICKET_PRICE,
            minTicketsPerRound: HARD_MIN_TICKETS_PER_ROUND,
            maxTicketsPerRound: HARD_MAX_TICKETS_PER_ROUND,
            maxTicketStepBps: HARD_MAX_TICKET_STEP_BPS,
            maxFloorStepBps: HARD_MAX_FLOOR_STEP_BPS,
            minLimitUpBps: HARD_MIN_LIMIT_UP_BPS,
            maxLimitUpBps: HARD_MAX_LIMIT_UP_BPS,
            maxAlphaBps: HARD_MAX_ALPHA_BPS,
            minWalletCap: HARD_MIN_WALLET_CAP,
            maxWalletCap: HARD_MAX_WALLET_CAP
        });
    }

    /// @notice The ranges new launches are checked against now.
    function bounds() external view returns (Bounds memory) {
        return _bounds;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    function setSigner(address signer_) external onlyOwner {
        if (signer_ == address(0)) revert ZeroAddress();
        signer = signer_;
        emit SignerSet(signer_);
    }

    function setPlatformRecipient(address recipient) external onlyOwner {
        if (recipient == address(0)) revert ZeroAddress();
        platformRecipient = recipient;
        emit PlatformRecipientSet(recipient);
    }

    function setCreationPaused(bool paused) external onlyOwner {
        creationPaused = paused;
        emit CreationPausedSet(paused);
    }

    function setPreset(uint256 presetId, bool allowed) external onlyOwner {
        presetAllowed[presetId] = allowed;
        emit PresetSet(presetId, allowed);
    }

    /// @notice Narrows (or widens back, never past the hard limits) the ranges of launches created from now on.
    ///         Launches already created keep their parameters.
    function setBounds(Bounds calldata b) external onlyOwner {
        _setBounds(b);
    }

    function _setBounds(Bounds memory b) private {
        Bounds memory h = hardLimits();
        if (
            b.minOpenPriceE18 < h.minOpenPriceE18 || b.maxOpenPriceE18 > h.maxOpenPriceE18
                || b.minOpenPriceE18 > b.maxOpenPriceE18 || b.minThresholdBps < h.minThresholdBps
                || b.minThresholdBps > 10_000 || b.maxTreasuryBps > h.maxTreasuryBps
                || b.minStairTreasuryBps < h.minStairTreasuryBps || b.minStairTreasuryBps > b.maxTreasuryBps
                || b.maxTaxBps > h.maxTaxBps || b.maxBaseTickets > h.maxBaseTickets
                || b.minPoolQuotaBps < h.minPoolQuotaBps || b.maxPoolQuotaBps > h.maxPoolQuotaBps
                || b.minPoolQuotaBps > b.maxPoolQuotaBps || b.minTicketPrice < h.minTicketPrice
                || b.maxTicketPrice > h.maxTicketPrice || b.minTicketPrice > b.maxTicketPrice
                || b.minTicketsPerRound < h.minTicketsPerRound || b.maxTicketsPerRound > h.maxTicketsPerRound
                || b.minTicketsPerRound > b.maxTicketsPerRound
                || b.maxTicketStepBps > h.maxTicketStepBps || b.maxFloorStepBps > h.maxFloorStepBps
                || b.minLimitUpBps < h.minLimitUpBps || b.maxLimitUpBps > h.maxLimitUpBps
                || b.minLimitUpBps > b.maxLimitUpBps || b.maxAlphaBps > h.maxAlphaBps
                || b.minWalletCap < h.minWalletCap || b.maxWalletCap > h.maxWalletCap || b.minWalletCap > b.maxWalletCap
        ) revert OutsideHardLimits();
        _bounds = b;
        emit BoundsSet(b);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert Unauthorized();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }
}
