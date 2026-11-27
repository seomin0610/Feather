//
//  UnicornConstants.swift
//  Feather
//
//  Created on 19.11.2026.
//

import Foundation

enum UnicornArch {
    static let arm64: Int32 = Int32(UC_ARCH_ARM64.rawValue)
    static let x86: Int32   = Int32(UC_ARCH_X86.rawValue)
}

enum UnicornMode {
    static let littleEndian: Int32 = Int32(UC_MODE_LITTLE_ENDIAN.rawValue)
    static let arm: Int32          = Int32(UC_MODE_ARM.rawValue)
    static let mode64: Int32       = Int32(UC_MODE_64.rawValue)
}

enum UnicornPerm {
    static let none: UInt32  = UC_PROT_NONE.rawValue
    static let read: UInt32  = UC_PROT_READ.rawValue
    static let write: UInt32 = UC_PROT_WRITE.rawValue
    static let exec: UInt32  = UC_PROT_EXEC.rawValue
    static let all: UInt32   = UC_PROT_ALL.rawValue
}

enum UnicornHookType {
    static let interrupt: Int32         = Int32(UC_HOOK_INTR.rawValue)
    static let instruction: Int32       = Int32(UC_HOOK_INSN.rawValue)
    static let code: Int32              = Int32(UC_HOOK_CODE.rawValue)
    static let block: Int32             = Int32(UC_HOOK_BLOCK.rawValue)
    static let memReadUnmapped: Int32   = Int32(UC_HOOK_MEM_READ_UNMAPPED.rawValue)
    static let memWriteUnmapped: Int32  = Int32(UC_HOOK_MEM_WRITE_UNMAPPED.rawValue)
    static let memFetchUnmapped: Int32  = Int32(UC_HOOK_MEM_FETCH_UNMAPPED.rawValue)
    static let memReadProt: Int32       = Int32(UC_HOOK_MEM_READ_PROT.rawValue)
    static let memWriteProt: Int32      = Int32(UC_HOOK_MEM_WRITE_PROT.rawValue)
    static let memFetchProt: Int32      = Int32(UC_HOOK_MEM_FETCH_PROT.rawValue)
    static let memRead: Int32           = Int32(UC_HOOK_MEM_READ.rawValue)
    static let memWrite: Int32          = Int32(UC_HOOK_MEM_WRITE.rawValue)
    static let memFetch: Int32          = Int32(UC_HOOK_MEM_FETCH.rawValue)
    static let memReadAfter: Int32      = Int32(UC_HOOK_MEM_READ_AFTER.rawValue)
    static let memInvalidUnmapped: Int32 = memReadUnmapped | memWriteUnmapped | memFetchUnmapped
}

enum UnicornError: UInt32 {
    case ok = 0
    case noMem = 1
    case arch = 2
    case handle = 3
    case mode = 4
    case version = 5
    case readUnmapped = 6
    case writeUnmapped = 7
    case fetchUnmapped = 8
    case hook = 9
    case invalidInsn = 10
    case map = 11
    case writeProt = 12
    case readProt = 13
    case fetchProt = 14
    case arg = 15
    case readUnaligned = 16
    case writeUnaligned = 17
    case fetchUnaligned = 18
    case hookExist = 19
    case resource = 20
    case exception = 21
}

enum UnicornARM64Reg {
    static let x0: Int32  = Int32(UC_ARM64_REG_X0.rawValue)
    static let x1: Int32  = Int32(UC_ARM64_REG_X1.rawValue)
    static let x2: Int32  = Int32(UC_ARM64_REG_X2.rawValue)
    static let x3: Int32  = Int32(UC_ARM64_REG_X3.rawValue)
    static let x4: Int32  = Int32(UC_ARM64_REG_X4.rawValue)
    static let x5: Int32  = Int32(UC_ARM64_REG_X5.rawValue)
    static let x6: Int32  = Int32(UC_ARM64_REG_X6.rawValue)
    static let x7: Int32  = Int32(UC_ARM64_REG_X7.rawValue)
    static let x8: Int32  = Int32(UC_ARM64_REG_X8.rawValue)
    static let x9: Int32  = Int32(UC_ARM64_REG_X9.rawValue)
    static let x10: Int32 = Int32(UC_ARM64_REG_X10.rawValue)
    static let x11: Int32 = Int32(UC_ARM64_REG_X11.rawValue)
    static let x12: Int32 = Int32(UC_ARM64_REG_X12.rawValue)
    static let x13: Int32 = Int32(UC_ARM64_REG_X13.rawValue)
    static let x14: Int32 = Int32(UC_ARM64_REG_X14.rawValue)
    static let x15: Int32 = Int32(UC_ARM64_REG_X15.rawValue)
    static let x16: Int32 = Int32(UC_ARM64_REG_X16.rawValue)
    static let x17: Int32 = Int32(UC_ARM64_REG_X17.rawValue)
    static let x18: Int32 = Int32(UC_ARM64_REG_X18.rawValue)
    static let x19: Int32 = Int32(UC_ARM64_REG_X19.rawValue)
    static let x20: Int32 = Int32(UC_ARM64_REG_X20.rawValue)
    static let x21: Int32 = Int32(UC_ARM64_REG_X21.rawValue)
    static let x22: Int32 = Int32(UC_ARM64_REG_X22.rawValue)
    static let x23: Int32 = Int32(UC_ARM64_REG_X23.rawValue)
    static let x24: Int32 = Int32(UC_ARM64_REG_X24.rawValue)
    static let x25: Int32 = Int32(UC_ARM64_REG_X25.rawValue)
    static let x26: Int32 = Int32(UC_ARM64_REG_X26.rawValue)
    static let x27: Int32 = Int32(UC_ARM64_REG_X27.rawValue)
    static let x28: Int32 = Int32(UC_ARM64_REG_X28.rawValue)
    static let x29: Int32 = Int32(UC_ARM64_REG_X29.rawValue)
    static let x30: Int32 = Int32(UC_ARM64_REG_X30.rawValue)
    static let sp: Int32   = Int32(UC_ARM64_REG_SP.rawValue)
    static let pc: Int32   = Int32(UC_ARM64_REG_PC.rawValue)
    static let nzcv: Int32 = Int32(UC_ARM64_REG_NZCV.rawValue)

    static let argumentRegisters: [Int32] = [x0, x1, x2, x3, x4, x5, x6, x7]
}

enum UnicornX86Reg {
    static let rax: Int32 = Int32(UC_X86_REG_RAX.rawValue)
    static let rbx: Int32 = Int32(UC_X86_REG_RBX.rawValue)
    static let rcx: Int32 = Int32(UC_X86_REG_RCX.rawValue)
    static let rdx: Int32 = Int32(UC_X86_REG_RDX.rawValue)
    static let rsi: Int32 = Int32(UC_X86_REG_RSI.rawValue)
    static let rdi: Int32 = Int32(UC_X86_REG_RDI.rawValue)
    static let rbp: Int32 = Int32(UC_X86_REG_RBP.rawValue)
    static let rsp: Int32 = Int32(UC_X86_REG_RSP.rawValue)
    static let r8: Int32  = Int32(UC_X86_REG_R8.rawValue)
    static let r9: Int32  = Int32(UC_X86_REG_R9.rawValue)
    static let r10: Int32 = Int32(UC_X86_REG_R10.rawValue)
    static let r11: Int32 = Int32(UC_X86_REG_R11.rawValue)
    static let r12: Int32 = Int32(UC_X86_REG_R12.rawValue)
    static let r13: Int32 = Int32(UC_X86_REG_R13.rawValue)
    static let r14: Int32 = Int32(UC_X86_REG_R14.rawValue)
    static let r15: Int32 = Int32(UC_X86_REG_R15.rawValue)
    static let rip: Int32 = Int32(UC_X86_REG_RIP.rawValue)

    static let argumentRegisters: [Int32] = [rdi, rsi, rdx, rcx, r8, r9]
}
