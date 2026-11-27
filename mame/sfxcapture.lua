-- Record the arcade's sound commands one at a time (tools/sfx.py capture).
--
-- The 68000 is held in a loop so the game sends nothing itself; the script
-- writes each command to the sound latch ($30C014) as the game would, with
-- command 01 (all channels off) before it, and the 6502 plays it on the
-- emulated YM2203 / YM3812 / OKI. MAME's -wavwrite records the output;
-- tools/sfx.py cuts it into one sample per command.
--
-- Environment:
--   ROBOCOP_SFX_DIR       where sfxcapture.log goes
--   ROBOCOP_SFX_COMMANDS  commands to play, hex, comma separated
--   ROBOCOP_SFX_SECONDS   time given to each command (default 4)
--   ROBOCOP_SFX_NOSTOP    1: no command 01 before each command
--   ROBOCOP_SFX_SEQLOG    1: also write sequence.log
--
-- sfxcapture.log: per command its number and the emulated time it was sent
-- (seconds from the start, which is where the WAV starts), then for each
-- chip the time of its last write, and the OKI phrases it started.
--
-- sequence.log: every time the 6502's sequencer moves a channel's sequence
-- pointer ($02A8 + x low, $02B8 + x high, x = 0-14): time, channel,
-- pointer. A piece of music loops where its pointers jump back
-- (tools/sfx.py finds the loops from it).

local OUT = os.getenv("ROBOCOP_SFX_DIR") or "work/sfx"
local seconds = tonumber(os.getenv("ROBOCOP_SFX_SECONDS") or "4")
local nostop = os.getenv("ROBOCOP_SFX_NOSTOP") == "1"
local seqlog = os.getenv("ROBOCOP_SFX_SEQLOG") == "1"
local commands = {}
for c in string.gmatch(os.getenv("ROBOCOP_SFX_COMMANDS") or "", "%x+") do
	commands[#commands + 1] = tonumber(c, 16)
end

local machine = manager.machine
local cpu = machine.devices[":maincpu"]
local mem = cpu.spaces["program"]
local snd = machine.devices[":audiocpu"].spaces["program"]
local region = machine.memory.regions[":maincpu"]

-- A bra.s * at the reset entry point, where the 68000 is parked.
local entry = (region:read_u16(4) << 16) | region:read_u16(6)
region:write_u16(entry, 0x60fe)

local log = assert(io.open(OUT .. "/sfxcapture.log", "w"))
log:write("command,sent,last_ym2203,last_ym3812,last_oki,oki_phrases\n")

local function now() return machine.time:as_double() end

-- An OKI command is a phrase byte (bit 7 set) then a channel / volume byte.
local last, phrases, phrase_next = {}, {}, false
taps = {
	snd:install_write_tap(0x0800, 0x0801, "ym2203", function() last.ym2203 = now() end),
	snd:install_write_tap(0x1000, 0x1001, "ym3812", function() last.ym3812 = now() end),
	snd:install_write_tap(0x3800, 0x3800, "oki", function(offset, data)
		last.oki = now()
		if phrase_next then
			phrase_next = false
		elseif (data & 0x80) ~= 0 then
			phrases[#phrases + 1] = string.format("%d", data & 0x7f)
			phrase_next = true
		end
	end),
}
if seqlog then
	seq = assert(io.open(OUT .. "/sequence.log", "w"))
	seq:write("time,channel,pointer\n")
	taps[#taps + 1] = snd:install_write_tap(0x02b8, 0x02c6, "seqptr", function(offset, data)
		local ch = offset - 0x02b8
		seq:write(string.format("%.6f,%d,%04x\n", now(), ch, (data << 8) | snd:read_u8(0x02a8 + ch)))
	end)
end

local START = 1.0		-- let the 6502 initialise first
local i, sent, stopped = 0, nil, false
local function t(x) return x and string.format("%.4f", x) or "" end
local function flush()
	if sent then
		log:write(string.format("%02x,%.4f,%s,%s,%s,%s\n", commands[i], sent, t(last.ym2203), t(last.ym3812), t(last.oki),
			table.concat(phrases, " ")))
	end
end

frame_sub = emu.add_machine_frame_notifier(function()
	cpu.state["PC"].value = entry
	cpu.state["SR"].value = 0x2700
	local tm = now()
	if tm < START then return end
	local slot = math.floor((tm - START) / seconds)
	if slot >= #commands then
		flush(); log:close()
		if seq then seq:close() end
		machine:exit()
		return
	end
	if slot + 1 ~= i then
		flush()
		i = slot + 1
		if not nostop then mem:write_u16(0x30c014, 0x01) end
		stopped, sent, last, phrases = true, nil, {}, {}
	elseif stopped and tm - START - slot * seconds > 0.1 then
		stopped = false
		last, phrases = {}, {}
		sent = now()
		mem:write_u16(0x30c014, commands[i])
	end
end)

print(string.format("RoboCop sound capture: %d commands, %g s each", #commands, seconds))
