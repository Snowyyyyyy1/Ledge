# x64 Explorer manifest evidence

This is an OS-build gate, not an application allowlist. Managed target HWNDs are admitted by the Native coordinator's live process identity and session checks.

- File version: Taskbar.dll 10.0.26100.9444 (x64)
- Microsoft binary source: `https://msdl.microsoft.com/download/symbols/Taskbar.dll/8DBF8CD1304000/Taskbar.dll`
- SHA-256: `5dceea036939acb4e43b801a7a63530f328edad164741e6529d3d32e9b1c5866`
- Microsoft PDB source: `https://msdl.microsoft.com/download/symbols/Taskbar.pdb/483327DB5FAC66CA1D844F9D8F5054CB1/Taskbar.pdb`
- PE CodeView GUID: `483327DB-5FAC-66CA-1D84-4F9D8F5054CB`; PE/DBI age 1, PDB info age 3.
- Generated via verify_symbols.py from matching Microsoft PE/PDB and llvm-pdbutil publics + summary; rejects mismatched GUID/DBI age/signature.
- Exact six-argument decorated `_HandleClick` symbol: RVA `0xA130C`. x64 entry saves RCX=self, RDX=ITaskBtnGroup, R8D=itemIndex, R9D=action; two remaining integer arguments remain on stack. Fixture verifies all six arguments survive pass-through.
- Exact class vtables and function prologues are verified against the file hash and mapped image before attachment. Unknown OS builds must not patch Explorer.

Compilation, offline disassembly and self-owned Detours fixtures are not physical x64 Explorer click acceptance. That remains a separate manual gate.
