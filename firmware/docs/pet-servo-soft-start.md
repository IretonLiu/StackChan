# Pet servo start and idle motion

The pet's servo rail remains off during hardware initialization. When behavior
requests servo power, the pet gateway enables the rail, waits 150 ms for the
servos, disables and verifies torque on both, reads and validates each real
position, writes and verifies a hold at that position, and only then enables
and verifies torque. An invalid position, a communication failure, or a failed
write/torque check causes a best-effort torque release and rail shutdown; the
app suppresses motion rather than using a synthetic fallback position.

The first home command uses speed 40/1000, and waking from sleep uses 75/1000.
The motion library maps these to spring profiles; they are not physical degrees
per second. Idle glances now start after a randomized 26–42 s pause, use yaw
magnitude 26–34 degrees and pitch 9 degrees, move/return at speed 45, and wait
4 s before returning. The usual angle limits and pitch stall protection remain
in effect. Individual servo targets remain in tenths of a degree.

## Important hardware limits

- Software cannot guarantee zero movement during the interval immediately
  after the rail powers up but before a servo accepts the torque-off command.
  Servo startup torque defaults and the electrical rail need physical testing;
  this sequence limits later commanded motion but does not prove no boot twitch.
- Test a **true cold power cycle**, not only a USB/MCU reset. Place the robot
  securely with free head travel, keep fingers clear, and be ready to remove
  power. An unsupported or out-of-range head position must fail closed.
- Test both axes, startup, sleep/wake and an idle sway. Confirm no fault logs,
  overheating or obstruction; verify that idle motions are visibly gentle.
- The 150 ms boot wait and UART acknowledgement behavior are unverified on
  real hardware until tested. If the handshake fails, the face and wake word
  continue, but the rail is turned off and servo motion remains suppressed.
