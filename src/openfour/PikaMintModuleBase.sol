// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IPikaMintFactoryCore {
    function core() external view returns (address);
}

/// @notice What both Mint OpenFour modules share (as Pika's `PikaModuleBase`): the Mint factory and the Core they
///         serve, the launch token and the Registry version snapshot.
/// @dev Implementations sit behind OpenFour Registry beacons; Core deploys one BeaconProxy per launch and initializes
///      it in the creation transaction. The factory and Core are implementation immutables: an instance initializes
///      only while the factory names that Core. The implementation itself holds a placeholder token, so it can never
///      be initialized. Built under OpenFour's compiler settings (0.8.24, paris, no transient storage).
abstract contract PikaMintModuleBase {
    /// @notice The Mint factory (`PikaMintFactory`).
    address public immutable factory;
    /// @dev OpenFour Core, the only caller of the migrate module's write entries.
    address internal immutable _core;

    address private constant IMPLEMENTATION = address(1);
    uint8 private constant LONG_VERSION = type(uint8).max;

    /// @dev The launch token this instance serves; zero until initialized. One slot with the short version below.
    address internal _token;
    bytes11 private _shortVersion;
    uint8 private _versionLength;
    string private _longVersion;

    error InvalidModuleConfiguration();
    error AlreadyInitialized();
    error OnlyCore();
    error WrongToken();

    constructor(address factory_, address core_) {
        if (factory_.code.length == 0 || core_.code.length == 0) revert InvalidModuleConfiguration();
        factory = factory_;
        _core = core_;
        _token = IMPLEMENTATION;
    }

    modifier onlyCore() {
        if (msg.sender != _core) revert OnlyCore();
        _;
    }

    /// @dev Binds a fresh instance to its launch, once. Core passes itself as `core_`.
    function _bind(address token_, address core_, string calldata version) internal {
        if (core_ != _core) revert InvalidModuleConfiguration();
        _start(token_, version);
    }

    /// @dev `_bind` for an entry Core does not pass itself to (the token module's `createToken`).
    function _start(address token_, string calldata version) internal {
        if (_token != address(0)) revert AlreadyInitialized();
        if (token_ == address(0) || IPikaMintFactoryCore(factory).core() != _core) {
            revert InvalidModuleConfiguration();
        }
        _token = token_;
        uint256 n = bytes(version).length;
        if (n <= 11) {
            // At most 11 bytes: the cast keeps them all.
            // forge-lint: disable-next-line(unsafe-typecast)
            _shortVersion = bytes11(bytes(version));
            // forge-lint: disable-next-line(unsafe-typecast)
            _versionLength = uint8(n);
        } else {
            _versionLength = LONG_VERSION;
            _longVersion = version;
        }
    }

    function _checkToken(address token_) internal view {
        if (token_ != _token) revert WrongToken();
    }

    /// @notice The launch token this instance serves.
    function token() public view returns (address) {
        return _token;
    }

    /// @notice OpenFour Core.
    function fourCore() public view returns (address) {
        return _core;
    }

    /// @dev The module's stable tag (`ITagDescriptor`), with the Registry version snapshot taken at creation.
    function _describe(string memory tag) internal view returns (bytes8, string memory, string memory) {
        return (bytes8(keccak256(bytes(tag))), tag, _version());
    }

    function _version() private view returns (string memory) {
        uint256 n = _versionLength;
        if (n == LONG_VERSION) return _longVersion;
        bytes11 v = _shortVersion;
        bytes memory out = new bytes(n);
        for (uint256 i; i < n; ++i) {
            out[i] = v[i];
        }
        return string(out);
    }
}
