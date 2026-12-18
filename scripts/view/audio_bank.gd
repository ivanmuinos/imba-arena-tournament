class_name AudioBank
extends Node
## Every ability and combat sound is a layered mix of real CC0 recordings (assets/third_party/oga_sfx: OpenGameArt packs;
## Kenney impact/UI packs for body hits and the interface). Nothing about an ability is synthesised.
## Footsteps, the round gong and the win jingle are recordings too (the "R" synth recipes are empty and kept only as a hook).
## Each event is a list of layers [group, pitch, dB, delay_s]: cast/charge + release/whoosh + impact, with a little random
## pitch and volume per play, a small room reverb send and a distance low-pass (three buses: near / mid / far).
## A sound with a position plays from that point of the world, so the camera hears it to the left or right; the volume
## by distance is still decided here. The arena has a quiet looping ambience bed.
## Mixing: what the player does or suffers goes through its own bus, which ducks everyone else's sounds while it plays
## and whose voices are never cut short by them; a limiter on Master keeps a 3v3 pile from clipping.
## Periodic damage (DoT ticks) never plays a sound.

const RATE := 22050
const POOL := 24
## Where the listener is (camera focus); positional sounds fade with distance.
var listener := Vector2.ZERO
var muted := false
## Extra gain in dB (the player's effects-volume setting).
var gain_db := 0.0

var _cache := {}
var _players: Array[AudioStreamPlayer] = []
var _next := 0
## Players for sounds that have a place in the world (stereo position from the camera).
const SPATIAL_POOL := 24
const EAR_HEIGHT := 1.2
var _spatial: Array[AudioStreamPlayer3D] = []
var _next_spatial := 0
var _ambience: AudioStreamPlayer
const AMBIENCE_DB := -20.0
var _buses_ready := false
const MINE_BUS := "SFX_mine"
const MASTER_CEILING_DB := -1.0
## Share of the ducked signal: half of it stays untouched, so other people's sounds never drop more than 6 dB (enemy casts must still be heard).
const DUCK_MIX := 0.5
## Copies of one event from other people that may start within ECHO_MS: more of the same adds noise, not information.
const ECHO_MAX := 3
const ECHO_MS := 70
var _echo := {}     # event -> start times (ms) of other people's recent copies
var _mine_voice := {}  # player node -> whether its current sound is the player's own

## Files that must never appear in a combat group: household/mechanical noises that read as a door lock or a page turn.
const BANNED_IN_COMBAT := ["metalLatch", "creak1", "bookFlip1", "bookOpen", "drawKnife1", "impactBell_heavy_000", "impactBell_heavy_001",
	"impactGlass_heavy_000", "impactGlass_heavy_001", "impactGlass_light_000", "impactWood_heavy_000"]

const SAMPLE_GROUPS := {
	# fire
	"fire_cast": ["fire_cast_1", "fire_cast_2"], "fire_whoosh": ["fire_whoosh"], "fire_big": ["fire_big_1", "fire_big_2"], "fire_hit": ["fire_hit_1", "fire_hit_2"],
	# frost
	"frost_cast": ["frost_cast"], "frost_crack": ["frost_crack_1", "frost_crack_2"], "frost_big": ["frost_big"],
	# arcane
	"arc_soft": ["arc_1", "arc_2", "arc_5"], "arc_bright": ["arc_3", "arc_4"], "arc_blink": ["arc_6"], "arc_seal": ["arc_7"],
	# shadow
	"shadow_cast": ["shadow_1", "shadow_2"], "shadow_swell": ["shadow_3"], "shadow_low": ["shadow_low"],
	# holy / healing
	"holy_chime": ["holy_1", "holy_2", "holy_3", "holy_4"], "holy_choir": ["holy_choir"], "heal": ["heal_1", "heal_2"],
	# physical
	"swish": ["swish_1", "swish_2", "swish_3", "swish_4"], "whoosh_long": ["whoosh_long"], "blade": ["blade_1", "blade_2", "blade_3"],
	"metal": ["metal_1", "metal_2", "metal_3"], "chain": ["chain_1"], "stone": ["stone_1", "stone_2"], "earth_big": ["earth_big"],
	"wood": ["wood_1"], "death": ["death_1"],
	# movement and round cues
	"step": ["step_1", "step_2", "step_3"], "gong": ["gong_1", "gong_2"], "win_jingle": ["win_brass"],
	# soft body impacts (Kenney Impact Sounds, assets/third_party/kenney_audio)
	"punch": ["impactPunch_heavy_000", "impactPunch_heavy_001"], "cloth": ["cloth1", "cloth2"],
	# Kenney Interface Sounds (assets/third_party/kenney_ui)
	"ui_hover": ["tick_001"], "ui_click": ["click_003"], "ui_back": ["back_002"], "ui_confirm": ["confirmation_002"],
	"ui_select": ["select_003"], "ui_tick": ["tick_002"], "ui_error": ["error_004"], "ui_count": ["tick_004"],
	"ui_whoosh": ["scroll_002"],
}
const UI_GROUPS := ["ui_hover", "ui_click", "ui_back", "ui_confirm", "ui_select", "ui_tick", "ui_error", "ui_count", "ui_whoosh"]

## event -> layers [group, pitch, extra dB, delay s]
const LAYERS := {
	"uiHover": [["ui_hover", 1.0, -10.0, 0.0]], "uiClick": [["ui_click", 1.0, -4.0, 0.0]], "uiBack": [["ui_back", 1.0, -5.0, 0.0]], "uiConfirm": [["ui_confirm", 1.0, -3.0, 0.0]],
	"uiSelect": [["ui_select", 1.0, -5.0, 0.0]], "uiTick": [["ui_tick", 1.0, -9.0, 0.0]], "error": [["ui_error", 1.0, -9.0, 0.0]], "tick": [["ui_count", 1.0, -4.0, 0.0]],
	"uiWhoosh": [["ui_whoosh", 1.0, -10.0, 0.0]],
	# generic
	"castStart": [["cloth", 1.3, -14.0, 0.0]],
	"hit": [["punch", 1.05, -4.0, 0.0], ["cloth", 1.2, -10.0, 0.02]],
	"crit": [["punch", 0.85, -3.0, 0.0], ["blade", 1.0, -9.0, 0.0], ["cloth", 1.0, -9.0, 0.03]],
	"hitSpell": [["punch", 1.4, -10.0, 0.0], ["arc_soft", 1.5, -14.0, 0.0]],
	"hitMe": [["punch", 1.2, -8.0, 0.0], ["cloth", 1.0, -9.0, 0.0]],            # melee / arrow hit on you: short organic thud
	"hitMeSpell": [["punch", 1.45, -11.0, 0.0], ["arc_soft", 1.6, -16.0, 0.0]],  # spell hit on you: softer, with a faint magical tail
	# spell impacts by school: a soft body thump under the school's own crack (fire bursts, ice cracks, shadow thuds...)
	"hitFire": [["punch", 1.3, -6.0, 0.0], ["fire_hit", 1.1, -1.0, 0.0]],
	"hitFrost": [["punch", 1.4, -7.0, 0.0], ["frost_crack", 1.25, -2.0, 0.0]],
	"hitArcane": [["punch", 1.4, -6.0, 0.0], ["arc_bright", 1.4, -6.0, 0.0]],
	"hitShadow": [["punch", 1.15, -5.0, 0.0], ["shadow_low", 1.3, -4.0, 0.0]],
	"hitHoly": [["punch", 1.4, -7.0, 0.0], ["holy_chime", 1.5, -5.0, 0.0]],
	# weapon on a body: the thud plus the edge biting in (a crit already has its own blade layer)
	# shots landing: an arrow thunks into wood and cloth, a bullet smacks with a metallic snap, a ball thuds
	"hitArrow": [["punch", 1.3, -2.0, 0.0], ["wood", 1.5, -3.0, 0.0], ["swish", 1.6, -12.0, 0.0]],
	"hitBullet": [["punch", 1.5, -1.0, 0.0], ["metal", 1.9, -4.0, 0.0]],
	"hitBall": [["punch", 0.9, 0.0, 0.0], ["cloth", 0.8, -3.0, 0.0]],
	"hitBlade": [["punch", 1.0, 0.0, 0.0], ["blade", 1.25, -1.0, 0.0], ["metal", 1.5, -7.0, 0.01]],
	"hitNature": [["punch", 1.3, -6.0, 0.0], ["wood", 1.3, -4.0, 0.0]],
	"death": [["death", 1.0, -3.0, 0.0]],
	# movement: a footstep per stride, cloth on take-off, a heavier step and a thud on landing
	"step": [["step", 1.0, -13.0, 0.0]], "jump": [["cloth", 1.15, -11.0, 0.0], ["swish", 0.7, -18.0, 0.0]],
	"land": [["step", 0.72, -5.0, 0.0], ["punch", 0.7, -13.0, 0.0]],
	# round cues: the arena gong opens the fight; brass for a win, a low gong for a loss
	"fight": [["gong", 1.0, -3.0, 0.0], ["earth_big", 0.8, -11.0, 0.0]],
	"win": [["win_jingle", 1.0, -2.0, 0.0]], "lose": [["gong", 0.6, -4.0, 0.0], ["shadow_low", 0.7, -6.0, 0.12]],
	"heal": [["heal", 1.0, -8.0, 0.0]], "healspell": [["holy_chime", 1.2, -6.0, 0.0], ["heal", 1.0, -7.0, 0.05]], "power": [["arc_bright", 1.0, -8.0, 0.0]], "absorb": [["holy_chime", 1.1, -9.0, 0.0]],
	"interrupt": [["metal", 1.3, -1.0, 0.0], ["frost_crack", 1.1, -4.0, 0.0], ["punch", 0.8, -4.0, 0.0]], "ccMe": [["shadow_low", 1.1, -8.0, 0.0]],
	"ccLand": [["chain", 1.25, -4.0, 0.0], ["arc_seal", 1.4, -7.0, 0.0]],  # a control landing on someone else: a short clink
	# fire
	"fireball": [["fire_cast", 1.0, -3.0, 0.0], ["fire_whoosh", 0.9, -8.0, 0.05]],
	"pyro": [["fire_big", 1.0, -3.0, 0.0], ["fire_whoosh", 0.7, -6.0, 0.1]],
	"dragonbreath": [["fire_big", 0.85, -2.0, 0.0], ["fire_whoosh", 0.8, -4.0, 0.05], ["whoosh_long", 1.1, -10.0, 0.0]],
	"meteorFall": [["whoosh_long", 0.6, -4.0, 0.0], ["fire_big", 0.6, -4.0, 0.15]],
	"boom": [["fire_hit", 0.8, -3.0, 0.0], ["stone", 0.8, -6.0, 0.03]],
	"bigBoom": [["earth_big", 0.8, -2.0, 0.0], ["fire_big", 0.55, -4.0, 0.02], ["stone", 0.6, -4.0, 0.05]],
	# frost
	"frostbolt": [["frost_cast", 1.0, 0.0, 0.0], ["arc_soft", 1.5, -14.0, 0.0], ["swish", 0.85, -10.0, 0.04]],
	"icelance": [["frost_cast", 1.35, 0.0, 0.0], ["swish", 1.3, -9.0, 0.0]],
	"blizzard": [["frost_big", 0.9, -4.0, 0.0], ["whoosh_long", 1.2, -12.0, 0.0]],
	"nova": [["frost_crack", 1.0, 0.0, 0.0], ["frost_big", 1.0, -6.0, 0.05]],
	# arcane
	"blink": [["arc_blink", 1.0, -5.0, 0.0], ["swish", 1.5, -10.0, 0.0]],
	"poly": [["arc_bright", 1.2, -6.0, 0.0]], "counter": [["arc_seal", 1.0, -6.0, 0.0], ["metal", 1.6, -14.0, 0.0]],
	"silence": [["arc_seal", 0.8, -6.0, 0.0], ["shadow_low", 1.0, -10.0, 0.0]],
	# physical
	"shot": [["swish", 1.35, -2.0, 0.0]], "aimed": [["swish", 0.9, -1.0, 0.0], ["whoosh_long", 1.4, -14.0, 0.0]],
	"conc": [["swish", 1.15, -4.0, 0.0], ["arc_soft", 1.3, -16.0, 0.0]], "volley": [["swish", 0.8, -2.0, 0.0], ["swish", 1.0, -4.0, 0.07], ["swish", 1.2, -5.0, 0.13]],
	"disengage": [["whoosh_long", 1.3, -6.0, 0.0], ["cloth", 1.3, -8.0, 0.0]], "trapSet": [["chain", 1.2, -8.0, 0.0], ["cloth", 1.0, -10.0, 0.0]],
	"trapHit": [["metal", 1.4, -8.0, 0.0], ["swish", 1.0, -8.0, 0.02]],
	"swing": [["swish", 1.0, -3.0, 0.0]], "heavySwing": [["swish", 0.7, -1.0, 0.0], ["blade", 0.9, -8.0, 0.05]],
	"charge": [["whoosh_long", 0.9, -5.0, 0.0], ["swish", 0.8, -6.0, 0.05]], "wall": [["metal", 0.7, -5.0, 0.0], ["stone", 0.9, -10.0, 0.0]],
	"storm": [["swish", 0.6, -2.0, 0.0], ["swish", 0.7, -3.0, 0.12], ["whoosh_long", 1.0, -8.0, 0.0]],
	# holy
	"smite": [["holy_chime", 1.3, -6.0, 0.0], ["arc_bright", 1.2, -12.0, 0.03], ["swish", 1.1, -11.0, 0.03]], "shieldUp": [["holy_chime", 0.9, -6.0, 0.0]],
	"renew": [["heal", 1.1, -12.0, 0.0]], "dispel": [["arc_soft", 1.3, -6.0, 0.0], ["holy_chime", 1.4, -12.0, 0.0]],
	"hymn": [["holy_choir", 1.0, -5.0, 0.0], ["holy_chime", 0.8, -12.0, 0.2]],
	# ki fighter
	"punch": [["swish", 1.6, -5.0, 0.0], ["stone", 1.8, -12.0, 0.03]], "kiblast": [["arc_bright", 0.9, -3.0, 0.0], ["whoosh_long", 1.6, -8.0, 0.0]],
	"flashstep": [["arc_blink", 1.4, -4.0, 0.0]], "kiguard": [["arc_seal", 0.8, -4.0, 0.0]],
	"awaken": [["earth_big", 1.4, -3.0, 0.0], ["holy_choir", 1.3, -6.0, 0.05], ["arc_bright", 0.7, -6.0, 0.1]],
	"kiwave": [["whoosh_long", 0.6, -1.0, 0.0], ["arc_bright", 0.6, -2.0, 0.0], ["earth_big", 1.0, -3.0, 0.1]],
	# wizard
	"spark": [["arc_soft", 1.6, -6.0, 0.0]], "stunbolt": [["arc_bright", 1.0, -3.0, 0.0], ["fire_hit", 1.4, -8.0, 0.0], ["swish", 1.2, -10.0, 0.02]],
	"disarm": [["arc_bright", 1.3, -4.0, 0.0], ["swish", 1.5, -8.0, 0.0]], "wardshield": [["arc_seal", 1.0, -5.0, 0.0]],
	"broom": [["whoosh_long", 1.2, -3.0, 0.0], ["cloth", 1.2, -8.0, 0.0]], "confuse": [["arc_soft", 0.8, -4.0, 0.0], ["arc_blink", 1.1, -8.0, 0.1]],
	"guardian": [["holy_choir", 1.1, -3.0, 0.0], ["arc_bright", 0.8, -6.0, 0.1]],
	# crack
	"kick": [["swish", 1.5, -4.0, 0.0], ["stone", 1.7, -10.0, 0.0]], "chip": [["swish", 1.2, -2.0, 0.0], ["stone", 1.4, -6.0, 0.0]],
	"dribble": [["whoosh_long", 1.5, -5.0, 0.0], ["cloth", 1.4, -8.0, 0.0]], "onetwo": [["swish", 1.6, -5.0, 0.0], ["swish", 1.6, -5.0, 0.15]],
	"golazo": [["earth_big", 1.0, -2.0, 0.0], ["holy_choir", 1.25, -6.0, 0.25]],
	# ronin
	"slash": [["blade", 1.2, -4.0, 0.0], ["swish", 1.3, -6.0, 0.0]], "tempest": [["swish", 1.5, -2.0, 0.0], ["blade", 1.4, -6.0, 0.03]],
	"windwall": [["whoosh_long", 0.7, -2.0, 0.0], ["whoosh_long", 1.0, -6.0, 0.2]], "sweep": [["whoosh_long", 1.4, -4.0, 0.0], ["blade", 1.2, -6.0, 0.1]],
	"flow": [["whoosh_long", 1.2, -8.0, 0.0], ["holy_chime", 1.6, -14.0, 0.0]], "lastbreath": [["whoosh_long", 0.8, -2.0, 0.0], ["blade", 0.8, -2.0, 0.15], ["earth_big", 1.3, -8.0, 0.2]],
	# counter-terrorist
	"rifle": [["metal", 1.7, -4.0, 0.0], ["fire_hit", 1.5, -8.0, 0.0]], "headshot": [["metal", 1.4, -2.0, 0.0], ["fire_hit", 1.2, -5.0, 0.0]],
	"flashbang": [["earth_big", 1.6, -3.0, 0.0], ["arc_bright", 1.5, -6.0, 0.0]], "kevlar": [["cloth", 0.8, -6.0, 0.0], ["metal", 0.6, -10.0, 0.05]],
	"knife": [["blade", 1.3, -5.0, 0.0]], "awp": [["earth_big", 1.2, -1.0, 0.0], ["metal", 0.9, -4.0, 0.0]],
	# nature (druid)
	"wrath": [["arc_soft", 1.1, -6.0, 0.0], ["swish", 1.2, -12.0, 0.0]], "regrowth": [["heal", 0.9, -8.0, 0.0]],
	"ironbark": [["stone", 0.8, -6.0, 0.0], ["earth_big", 1.2, -14.0, 0.05]], "cyclone": [["whoosh_long", 0.8, -4.0, 0.0], ["whoosh_long", 1.1, -8.0, 0.15]],
	"tranquility": [["holy_choir", 0.85, -6.0, 0.0], ["heal", 0.7, -10.0, 0.2]],
	# shadow
	"blind": [["shadow_cast", 1.0, -5.0, 0.0], ["swish", 0.8, -10.0, 0.0]], "vanish": [["shadow_cast", 0.8, -6.0, 0.0], ["whoosh_long", 1.2, -8.0, 0.0]],
	"deathmark": [["shadow_swell", 0.8, -6.0, 0.0], ["metal", 0.7, -14.0, 0.1]], "scream": [["shadow_swell", 0.9, -3.0, 0.0], ["shadow_low", 0.8, -6.0, 0.05]],
	"shadowbolt": [["shadow_cast", 1.15, -4.0, 0.0], ["swish", 0.8, -12.0, 0.0]], "corruption": [["shadow_cast", 0.85, -5.0, 0.0]],
	"agony": [["shadow_cast", 0.7, -5.0, 0.0], ["shadow_low", 1.2, -12.0, 0.0]], "darkpact": [["shadow_low", 0.9, -4.0, 0.0], ["holy_chime", 0.5, -16.0, 0.1]],
	"drainlife": [["shadow_swell", 1.1, -6.0, 0.0], ["heal", 0.8, -12.0, 0.25]], "soulrot": [["shadow_swell", 0.7, -3.0, 0.0], ["earth_big", 0.9, -9.0, 0.05]],
}

## Synth recipes ([wave, at_s, dur_s, f0, f1, vol] per layer) for events without a recording. None are left.
const R := {}


func _ready() -> void:
	for group in SAMPLE_GROUPS.values():
		for file in group:
			_sample(file)
	_make_buses()
	for i in POOL:
		var p := AudioStreamPlayer.new()
		add_child(p)
		_players.append(p)
	for i in SPATIAL_POOL:
		var p3 := AudioStreamPlayer3D.new()
		p3.attenuation_model = AudioStreamPlayer3D.ATTENUATION_DISABLED  # play() already fades by distance
		p3.attenuation_filter_cutoff_hz = 20500.0  # and the far buses already muffle
		p3.panning_strength = 0.85
		add_child(p3)
		_spatial.append(p3)
	_ambience = AudioStreamPlayer.new()
	add_child(_ambience)


## The arena's ambience bed: a low, quiet loop under the whole match.
func start_ambience() -> void:
	var stream := _sample("amb_rumble") as AudioStreamOggVorbis
	if stream == null:
		return
	stream.loop = true
	_ambience.stream = stream
	_ambience.volume_db = AMBIENCE_DB + gain_db
	if not muted:
		_ambience.play()


func stop_ambience() -> void:
	_ambience.stop()


## Voice to use next, starting at `from`: a free one, else the oldest that is not the player's own. Other people's
## sounds get -1 (dropped) when every voice is busy with the player's; the player's then take the oldest.
static func pick_voice(busy: Array, mine: Array, from: int, is_mine: bool) -> int:
	var steal := -1
	for k in busy.size():
		var i := (from + k) % busy.size()
		if not busy[i]:
			return i
		if steal < 0 and not mine[i]:
			steal = i
	return from if steal < 0 and is_mine else steal


## Whether another copy of `sound` by someone else may start now.
func _echo_ok(sound: String, now: int) -> bool:
	var recent: Array = _echo.get(sound, []).filter(func(t): return now - t < ECHO_MS)
	var ok := recent.size() < ECHO_MAX
	if ok:
		recent.append(now)
	_echo[sound] = recent
	return ok


## The SFX buses with a shared-style room reverb send; the far ones also low-pass (distant sounds lose their highs).
func _make_buses() -> void:
	if _buses_ready:
		return
	for spec in [["SFX_near", 20500.0], ["SFX_mid", 5500.0], ["SFX_far", 2200.0], [MINE_BUS, 20500.0]]:
		if AudioServer.get_bus_index(spec[0]) >= 0:
			continue
		AudioServer.add_bus()
		var i := AudioServer.bus_count - 1
		AudioServer.set_bus_name(i, spec[0])
		AudioServer.set_bus_send(i, "Master")
		var lp := AudioEffectLowPassFilter.new()
		lp.cutoff_hz = spec[1]
		AudioServer.add_bus_effect(i, lp)
		var rv := AudioEffectReverb.new()
		rv.room_size = 0.35
		rv.damping = 0.6
		rv.wet = 0.1
		rv.dry = 0.95
		AudioServer.add_bus_effect(i, rv)
		if spec[0] != MINE_BUS:
			var duck := AudioEffectCompressor.new()
			duck.sidechain = MINE_BUS
			duck.threshold = -20.0
			duck.ratio = 2.0
			duck.attack_us = 2000.0
			duck.release_ms = 180.0
			duck.mix = DUCK_MIX
			AudioServer.add_bus_effect(i, duck)
	var limited := false
	for e in AudioServer.get_bus_effect_count(0):
		limited = limited or AudioServer.get_bus_effect(0, e) is AudioEffectHardLimiter
	if not limited:
		var lim := AudioEffectHardLimiter.new()
		lim.ceiling_db = MASTER_CEILING_DB
		AudioServer.add_bus_effect(0, lim)
	_buses_ready = true


func _exit_tree() -> void:
	for p in _players + _spatial + [_ambience]:
		if p != null:
			p.stop()
			p.stream = null
	_cache.clear()


## pos: world (x, z) of the source; Vector2.INF = not positional.
## Impact event of a spell of `school` ("hitFire", "hitFrost"...), or the generic magical hit for one without its own.
## A weapon blow (Golpe, Puñalada, Cruzado...) rather than a shot or a spell: it sounds and lands like steel.
static func is_weapon(cls: String, ability: String, spec := "") -> bool:
	return bool(GameData.find_ability(cls, ability, spec).get("melee", false))


## Shots that land with their own sound and a spray out the far side (arrows, bullets, balls); "" for anything else.
const SHOT_HIT := {
	"shot": "hitArrow", "aimed": "hitArrow",
	"rifle": "hitBullet", "headshot": "hitBullet", "awp": "hitBullet",
	"pass": "hitBall", "chip": "hitBall", "golazo": "hitBall",
}


static func shot_hit(ability: String) -> String:
	return SHOT_HIT.get(ability, "")


static func spell_hit(school: String) -> String:
	var ev := "hit" + school.capitalize()
	return ev if LAYERS.has(ev) else "hitSpell"


## `mine`: the player caused it. Sounds without a place (hits on the player, round cues) always count as the player's.
func play(sound: String, pos := Vector2.INF, max_dist := 70.0, mine := false) -> void:
	if muted or _players.is_empty() or not (LAYERS.has(sound) or R.has(sound)):
		return
	var vol := 0.0
	var bus := "SFX_near"
	if pos != Vector2.INF:
		var d := pos.distance_to(listener)
		if d > max_dist:
			return
		vol = -clampf(d / 3.0, 0.0, 24.0)
		bus = "SFX_near" if d < 18.0 else ("SFX_mid" if d < 40.0 else "SFX_far")
	if not LAYERS.has(sound):
		_fire(_stream(sound), 1.0, vol - 6.0 + gain_db, "SFX_near", pos)
		return
	var is_ui := sound.begins_with("ui") or sound == "error" or sound == "tick"
	if not is_ui:
		if mine or pos == Vector2.INF:
			bus = MINE_BUS
		elif not _echo_ok(sound, Time.get_ticks_msec()):
			return
	for layer in LAYERS[sound]:
		var group: Array = SAMPLE_GROUPS[layer[0]]
		var stream := _sample(group.pick_random())
		var pitch: float = float(layer[1]) * (1.0 if is_ui else randf_range(0.95, 1.05))
		var db: float = vol - 6.0 + gain_db + float(layer[2]) + (0.0 if is_ui else randf_range(-1.5, 1.0))
		var delay: float = layer[3]
		if delay <= 0.0 or not is_inside_tree():
			_fire(stream, pitch, db, "SFX_near" if is_ui else bus, pos)
		else:
			get_tree().create_timer(delay).timeout.connect(_fire.bind(stream, pitch, db, bus, pos))


func _fire(stream: AudioStream, pitch: float, db: float, bus: String, pos := Vector2.INF) -> void:
	if _players.is_empty():
		return
	var spatial := pos != Vector2.INF and not _spatial.is_empty()
	var pool: Array = _spatial if spatial else _players
	var mine := bus == MINE_BUS
	var i := pick_voice(pool.map(func(q): return q.playing), pool.map(func(q): return _mine_voice.get(q, false)),
		_next_spatial if spatial else _next, mine)
	if i < 0:
		return
	var p: Node = pool[i]
	_mine_voice[p] = mine
	if spatial:
		_next_spatial = (i + 1) % SPATIAL_POOL
		(p as AudioStreamPlayer3D).position = Vector3(pos.x, EAR_HEIGHT, pos.y)
	else:
		_next = (i + 1) % POOL
	p.stream = stream
	p.pitch_scale = pitch
	p.volume_db = db
	p.bus = bus if AudioServer.get_bus_index(bus) >= 0 else "Master"
	p.play()


func toggle_mute() -> bool:
	muted = not muted
	if _ambience != null and _ambience.stream != null:
		_ambience.stream_paused = muted
		if not muted and not _ambience.playing:
			_ambience.play()
	return muted


func _sample(file: String) -> AudioStream:
	if not _cache.has(file):
		for path in ["res://assets/third_party/oga_sfx/%s.wav" % file, "res://assets/third_party/oga_sfx/%s.ogg" % file, "res://assets/third_party/kenney_audio/%s.ogg" % file, "res://assets/third_party/kenney_ui/%s.ogg" % file]:
			if ResourceLoader.exists(path):
				_cache[file] = load(path)
				break
	return _cache.get(file)


func _stream(sound: String) -> AudioStream:
	if _cache.has(sound):
		return _cache[sound]
	var layers: Array = R[sound]
	var total := 0.0
	for l in layers:
		total = maxf(total, l[1] + l[2])
	var n := int(total * RATE) + 1
	var buf := PackedFloat32Array()
	buf.resize(n)
	var rng := RandomNumberGenerator.new()
	rng.seed = hash(sound)
	for l in layers:
		var start := int(l[1] * RATE)
		var count := int(l[2] * RATE)
		var phase := 0.0
		var lp := 0.0
		for i in count:
			var k := float(i) / count
			var env := (1.0 - k) * minf(1.0, i / 90.0)  # linear decay with a tiny attack
			var s := 0.0
			match l[0]:
				"noise":
					lp += (rng.randf_range(-1.0, 1.0) - lp) * clampf(l[3], 0.02, 1.0)
					s = lp
				_:
					var f: float = lerpf(l[3], l[4], k)
					phase = fmod(phase + f / RATE, 1.0)
					match l[0]:
						"sine": s = sin(phase * TAU)
						"square": s = 1.0 if phase < 0.5 else -1.0
						"saw": s = phase * 2.0 - 1.0
			buf[start + i] += s * env * l[5]
	var bytes := PackedByteArray()
	bytes.resize(n * 2)
	for i in n:
		bytes.encode_s16(i * 2, int(clampf(buf[i], -1.0, 1.0) * 30000.0))
	var w := AudioStreamWAV.new()
	w.format = AudioStreamWAV.FORMAT_16_BITS
	w.mix_rate = RATE
	w.stereo = false
	w.data = bytes
	_cache[sound] = w
	return w
