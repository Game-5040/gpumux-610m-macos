DefinitionBlock ("", "SSDT", 2, "SHANG", "LPS0P2", 0x00000002)
{
    /*
     * Phase 2 + Phase 3A Hook:
     *  - \_SB.LPS0 / \_GPE.LXEN: 仅 Darwin 返回 1，启用 Apple Deep Idle (sleep type 7)
     *  - \_SB.PEP.S0EN / S0EX: 调用固件 \_SB.PEP._DSM (MS UUID 11e00d56-...) Func 3/5/6/4，
     *    触发 EC0.UPHK (OSLT=3, CSFG=1, PSKB=1, PSTP=1, GPIO 0x54=0) 停风扇 + 呼吸灯 + 启用键盘/触控板唤醒
     *  - \_SB.PEP.GPOF / GPON: Phase 3A 预留（默认关闭，仅 sysctl kern.s0halt_gpupwr=1 时调用），
     *    解锁 \NVDE=1 并调用 \_SB.PCI0.GPP0.PG00._OFF/_ON 真切/恢复 RTX 5070 供电轨
     * 非 Darwin (Windows / Linux) 零影响。
     */
    External (_SB_.PEP, DeviceObj)
    External (_SB_.PEP._DSM, MethodObj)    // 4 Arguments
    External (_SB_.PCI0.GPP0.GSTA, MethodObj)
    External (_SB_.PCI0.GPP0.PG00._OFF, MethodObj)
    External (_SB_.PCI0.GPP0.PG00._ON, MethodObj)
    External (NVDE, IntObj)

    Scope (\_SB)
    {
        Method (LPS0, 0, NotSerialized)
        {
            If (_OSI ("Darwin"))
            {
                Return (One)
            }
            Return (Zero)
        }
    }

    Scope (\_GPE)
    {
        Method (LXEN, 0, NotSerialized)
        {
            If (_OSI ("Darwin"))
            {
                Return (One)
            }
            Return (Zero)
        }
    }

    Scope (\_SB.PEP)
    {
        Method (S0EN, 0, Serialized)
        {
            If (CondRefOf (\_SB.PEP._DSM))
            {
                \_SB.PEP._DSM (ToUUID ("11e00d56-ce64-47ce-837b-1f898f9aa461"), Zero, 0x03, Package (Zero){})
                \_SB.PEP._DSM (ToUUID ("11e00d56-ce64-47ce-837b-1f898f9aa461"), Zero, 0x05, Package (Zero){})
                Return (One)
            }
            Return (Zero)
        }

        Method (S0EX, 0, Serialized)
        {
            If (CondRefOf (\_SB.PEP._DSM))
            {
                \_SB.PEP._DSM (ToUUID ("11e00d56-ce64-47ce-837b-1f898f9aa461"), Zero, 0x06, Package (Zero){})
                \_SB.PEP._DSM (ToUUID ("11e00d56-ce64-47ce-837b-1f898f9aa461"), Zero, 0x04, Package (Zero){})
                Return (One)
            }
            Return (Zero)
        }

        Method (GPOF, 0, Serialized)
        {
            If (CondRefOf (\_SB.PCI0.GPP0.PG00._OFF))
            {
                If (CondRefOf (\_SB.PCI0.GPP0.GSTA))
                {
                    If ((\_SB.PCI0.GPP0.GSTA () == Zero))
                    {
                        Return (Zero)
                    }
                }
                If (CondRefOf (\NVDE))
                {
                    \NVDE = One
                }
                \_SB.PCI0.GPP0.PG00._OFF ()
                Return (One)
            }
            Return (Zero)
        }

        Method (GPON, 0, Serialized)
        {
            If (CondRefOf (\_SB.PCI0.GPP0.PG00._ON))
            {
                If (CondRefOf (\NVDE))
                {
                    \NVDE = One
                }
                \_SB.PCI0.GPP0.PG00._ON ()
                Return (One)
            }
            Return (Zero)
        }
    }
}
