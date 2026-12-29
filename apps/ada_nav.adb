-- REMOX Ada 2012 / SPARK Air-Navigation Tandem Lockstep Computer
-- Runs simultaneously on Core 1 (Summer) and Core 2 (Autumn) from the same
-- immutable Stage-2 RX binary, enforcing Ada constrained-subtype range checks
-- and voting every navigation frame via `SYS_TANDEM_VOTE (355)`!
with Remox_POSIX; use Remox_POSIX;

procedure Ada_Nav is
   subtype Heading_Cdeg is Integer range 0 .. 35999;       -- 0.00 .. 359.99 deg
   subtype Pitch_Milli  is Integer range -30000 .. 30000;  -- -30.0 .. +30.0 deg
   subtype Roll_Milli   is Integer range -45000 .. 45000;  -- -45.0 .. +45.0 deg
   subtype Throttle_Bp  is Integer range 0 .. 10000;       -- 0.00 .. 100.00 %

   Cpu       : Integer := Get_Cpu;
   Fault_Arg : Integer := Get_Arg;
   Heading   : Heading_Cdeg := 9000;
   Pitch     : Pitch_Milli := 0;
   Roll      : Roll_Milli := 0;
   Throttle  : Throttle_Bp := 7500;
   Agreed    : Integer := 0;
   Diverged  : Integer := 0;
   Verdict   : Integer := 0;
begin
   for Frame in 1 .. 10 loop
      Heading  := (9000 + Frame * 125) mod 36000;
      Pitch    := 1500 - Frame * 100;
      Roll     := (Frame - 5) * 400;
      Throttle := 7500 + Frame * 50;

      -- Simulated Byzantine fault when launched via `tandem fault` (arg = 1 on Core 1)
      if Fault_Arg = 1 and Frame = 5 then
         Pitch := Pitch + 9999;
      end if;

      Verdict := Tandem_Vote (Frame, Heading, Pitch, Roll, Throttle);
      if Verdict = 1 then
         Agreed := Agreed + 1;
      else
         Diverged := Diverged + 1;
      end if;
   end loop;

   Put_Line_Int ("[ADA-NAV] Tandem flight computer finished on CPU=", Cpu);
   Put_Line_Int ("[ADA-NAV] Unanimous lockstep votes=", Agreed);
   if Diverged > 0 then
      Put_Line_Int ("[ADA-NAV] Byzantine faults isolated=", Diverged);
   end if;
   Exit_Process (0);
end Ada_Nav;
