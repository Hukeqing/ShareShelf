# AMSMB2 dependency

Sources from AMSMB2 4.0.3 (1726aaaf7adf63d7d1d2a0c5d1b0e635028215c0), including the bundled libsmb2 sources.
The package includes the upstream license files. Tests and build metadata for other build systems are omitted.

ShareShelf configures the client to offer only SMB 3 dialects. The local libsmb2 code also checks the negotiated dialect before authentication. ShareShelf requires encryption when it opens a share.

## ShareShelf changes

- `Package.swift`: local SwiftPM package, dynamic AMSMB2 product and Apple platform build configuration.
- `AMSMB2/Context.swift` and `Dependencies/libsmb2/lib/libsmb2.c`: restrict ShareShelf connections to SMB 3 and reject an unexpected negotiated dialect.
- `AMSMB2/AMSMB2.swift`: allow share discovery over an encrypted SMB 3 connection to IPC$.
- `Dependencies/libsmb2/lib/ps2/smb2_fio.c`: removed the default debug destination and login on 2026-12-10. The PS2 implementation is excluded from ShareShelf builds.

The vendored libsmb2 Apple configuration reports version 4.0.0. Use the AMSMB2 commit above as the source baseline for this snapshot rather than inferring the exact libsmb2 revision from that generated version string.
