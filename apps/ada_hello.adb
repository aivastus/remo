-- REMOX Ada 2012 / SPARK Hello World
-- Compiles natively to a freestanding ARMv7 PL0 split-W^X `.rapp` binary via `tools/adac.py`
-- and executes inside a hardware-isolated ARMv7 MMU Domain + PL2 Stage-2 sandbox!
with Remox_POSIX; use Remox_POSIX;

procedure Ada_Hello is
   subtype Core_Id is Integer range 0 .. 3;
   subtype Pid_Range is Integer range 1 .. 65535;
   Cpu : Core_Id := Get_Cpu;
   Pid : Pid_Range := Get_Pid;
begin
   Put_Line ("[ADA-2012] Hello from Ada/SPARK on REMOX bare-metal ARMv7!");
   Put_Line_Int ("[ADA-2012] Hardware split-W^X PL0 sandbox PID=", Pid);
   Put_Line_Int ("[ADA-2012] Four Seasons Core_Id (range 0..3 verified)=", Cpu);
   Exit_Process (0);
end Ada_Hello;
