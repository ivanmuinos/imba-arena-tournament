class_name MatchView
extends Node3D
## One match as the player sees it: scenery, fighters, effects, camera, HUD and input
## (port of the frame loop / input / event handling in src/main.ts).

signal finished(end_msg: Dictionary, rows: Array)
## Practice arena / tutorial: the side panel asked to switch champion or to leave; and what the player just did (see TutorialFlow).
signal practice_switch(cls: String, spec: String)
signal leave_requested
## The local player confirmed "Rendirse" (offline and tournament matches only).
signal forfeit_requested
signal gameplay_event(name: String)

const PICK_MIN_RADIUS := 22.0  # px: far-away units stay clickable
## ControlBindings actions that, on the keyboard, belong to Keybinds (only their controller buttons apply).
const KEYBINDS_OWNED := ["slot_0", "slot_1", "slot_2", "slot_3", "slot_4", "jump", "target", "mute", "ally_0", "ally_1", "ally_2"]

var client: GameClient
var chat: ChatPanel
var _pad := -1
var _pad_aim := false
var _ground_distance := 10.0
var world: ArenaWorld
var cam: CameraRig
var fx: FxManager
var hud: Hud
var audio: AudioBank
var views := {}
var my_id := -1
var my_team := "red"
var my_cls := "mage"
var my_spec := ""
var my_talents: Array = []
var me: Dictionary = {}
var last_state: Dictionary = {}
var controller := PlayerController.new()
var macros := MacroStore.new()
var keybinds := Keybinds.shared()
var binding := false
var _macro_chain: Array = []  # [[slot, unit]] waiting for the global cooldown
var _seq_step := {}  # macro index -> next /castsequence step
var _seq_at := {}  # macro index -> last press (ms)
var predictor := Predictor.new()
## false for automated runs (screenshots, smoke tests) so the real mouse is left alone.
var capture_mouse := true
## Smoke tests: a scripted player that moves, targets and casts at random (--drive).
var drive_bot := false
## Screenshots: keep an enemy selected (and start the auto-attack when the class has one).
var demo_target := false
## alta | media | baja | auto (auto starts at alta and drops when fps stays low).
var gfx_choice := "auto"
var gfx_level := "alta"
## Practice arena (the yard) / guided tutorial inside it.
var practice := false
var _lesson_spawn := Vector2.INF
## Offline and tournament matches: the Esc menu's leave button gives up. `forfeit_tournament` words it as a tournament loss.
var forfeit_enabled := false
var forfeit_tournament := false
var tutorial := false
var practice_panel: PracticePanel = null
var game_menu: GameMenu = null

var _roster: Array = []
var _state_ms := 0.0
var _look := false  # cursor hidden and captured while dragging with a button
var _hover := -1
var _face := 0.0  # the character's facing (yaw), independent of the camera until mouselook
var _lmb := false
var _rmb := false
var _press := {}  # button -> screen position where it went down
var _dragged := {}  # button -> true once it turned into a drag
var _saved_mouse := Vector2.ZERO
var _reticle: MeshInstance3D
var _ground_point := Vector2.ZERO
var _sent_target := -2
var _last_target_sync := 0.0
var _last_sent := {"dx": 0.0, "dz": 0.0, "ax": 0.0, "az": 0.0, "at": 0.0}
var _prev_casting := {}
var _pending_end := {}
var _end_at := 0.0
var _active := false
var _last_prep_tick := -1
var _auto := AutoQuality.new()
var _fps_t := 0.0
var _my_kick := -1  # unit I just interrupted: its "INTERRUMPIDO" label follows and sounds as mine
var _pause_until := 0.0  # ms: the view holds still until then (hit pause)
var _paused := false
var _fps_n := 0
var _drive_cast_at := 0.0
var _drive_tab_at := 0.0
var _drive_jump_at := 0.0
var _spectating := -1
var _panel_ms := 0.0


## Only allies present in the filtered snapshot are eligible; never exposes hidden enemies.
static func spectate_id(units: Array, own: int, team: String, current: int, cycle := false, roster: Array = []) -> int:
	var ids: Array = []
	for u in units:
		var unit_team: String = u.get("team", "")
		for entry in roster:
			if int(entry.id) == int(u.id):
				unit_team = entry.team
				break
		if int(u.id) != own and unit_team == team and u.alive:
			ids.append(int(u.id))
	if ids.is_empty():
		return -1
	var index := ids.find(current)
	return int(ids[(index + 1) % ids.size()]) if cycle or index < 0 else current


func start(p_client: GameClient, msg: Dictionary) -> void:
	client = p_client
	my_id = int(msg.you)
	_roster = msg.roster
	var mine: Dictionary = _roster.filter(func(r): return r.id == my_id)[0]
	my_team = mine.team
	my_cls = mine.cls
	my_spec = str(mine.get("spec", ""))
	my_talents = mine.get("talents", [])
	world = ArenaWorld.new()
	add_child(world)
	world.setup(GameMap.create(msg.map))
	cam = CameraRig.new()
	add_child(cam)
	cam.current = true
	fx = FxManager.new()
	add_child(fx)
	fx.setup(world)
	fx.shake.connect(func(amount, x, z): if Vector2(x - predictor.m.x, z - predictor.m.z).length() < 14.0: cam.add_shake(amount))
	for r in _roster:
		var v := UnitView.new()
		add_child(v)
		v.setup(r, r.id == my_id, world)
		v.predicted = r.id == my_id
		views[r.id] = v
		v.landed.connect(func(pos: Vector3):
			audio.play("land", Vector2(pos.x, pos.z), 30.0)
			fx.dash(pos.x, pos.z))
		v.stepped.connect(func(pos: Vector3): audio.play("step", Vector2(pos.x, pos.z), 22.0))
		v.jumped.connect(func(pos: Vector3): audio.play("jump", Vector2(pos.x, pos.z), 22.0))
	hud = Hud.new()
	add_child(hud)
	hud.setup(_roster, my_id, my_cls, my_team, my_spec, my_talents)
	hud.frame_clicked.connect(_on_frame_clicked)
	hud.macro_pressed.connect(run_macro)
	practice = str(msg.map) == GameMap.PRACTICE_ID or GameMap.is_lesson_map(str(msg.map))
	hud.practice = practice
	if GameMap.is_lesson_map(str(msg.map)):
		hud.practice_title = "Academia" if str(msg.map) == GameMap.ACADEMY_ID else GameMap.VALLEY_NAME
		hud.hide_absent_frames = true
		var at = msg.get("spawn")
		if typeof(at) == TYPE_DICTIONARY and at.has("x") and at.has("z"):
			_lesson_spawn = Vector2(float(at.x), float(at.z))
	if practice and not tutorial:
		_build_practice_panel()
	_build_game_menu()
	controller.setup(my_cls, my_team, my_spec, my_talents)
	controller.ready_at = hud.ready_at
	predictor.place(mine_spawn().x, mine_spawn().y, world.map)
	_face_enemy()
	audio = AudioBank.new()
	audio.gain_db = linear_to_db(maxf(0.001, SettingsStore.shared().get_value("sfx")))
	add_child(audio)
	audio.start_ambience()
	client.state_received.connect(_on_state)
	client.fx_received.connect(_on_fx)
	client.kill_received.connect(func(m): hud.kill(m))
	client.server_error.connect(_on_server_error)
	client.match_ended.connect(_on_end)
	gfx_level = Quality.resolve(gfx_choice, Quality.initial_level(RenderingServer.get_video_adapter_type(), Quality.compatibility_renderer()))
	_apply_level(gfx_level)
	_active = true
	hud.lock_hint.visible = false
	_reticle = _make_reticle()
	add_child(_reticle)
	CursorKit.reset()
	# First frame: camera on the spawn point.
	cam.chase(predictor.m.x, predictor.m.z, 0.016, world, true)


func _build_practice_panel() -> void:
	practice_panel = PracticePanel.new().setup(my_cls, my_spec)
	practice_panel.reset_pressed.connect(func(): client.send_practice("reset"))
	practice_panel.nocd_toggled.connect(func(on): client.send_practice("nocd", on))
	practice_panel.ult_pressed.connect(func(): client.send_practice("ult"))
	practice_panel.class_changed.connect(func(c, s): practice_switch.emit(c, s))
	practice_panel.menu_pressed.connect(func(): leave_requested.emit())
	hud.add_overlay(practice_panel, 132.0, 12.0, false)


## The Esc menu: HUD sizes and volumes apply live; leaving goes back to the main menu.
func _build_game_menu() -> void:
	game_menu = GameMenu.new()
	hud.add_modal(game_menu)
	if practice:
		game_menu.set_leave_text("Volver al menú")
	elif forfeit_enabled:
		game_menu.set_leave_text(GameMenu.forfeit_text(forfeit_tournament))
	elif client.is_host and not (client.transport is LoopbackTransport):
		game_menu.set_leave_text("Abandonar (cierra la partida a todos)")
	game_menu.setting_changed.connect(_on_menu_setting)
	game_menu.binds_pressed.connect(func(): set_binding(true))
	game_menu.keys_changed.connect(hud.refresh_keys)
	game_menu.leave_pressed.connect(_on_menu_leave)
	game_menu.quit_pressed.connect(func(): get_tree().quit())


## Against bots there is no one to leave: the button gives up and the match ends as a loss.
func _on_menu_leave() -> void:
	if forfeit_enabled and not practice:
		game_menu.close()
		forfeit_requested.emit()
	else:
		leave_requested.emit()


func _on_menu_setting(key: String) -> void:
	match key:
		"master":
			UiSound.apply_volumes()
		"sfx":
			audio.gain_db = linear_to_db(maxf(0.001, SettingsStore.shared().get_value("sfx")))
		"sens", "shake", "hit_pause":
			pass  # read every time they are used
		_:
			hud.apply_scales()


func open_menu() -> void:
	_release_gameplay()
	game_menu.kit_cls = my_cls
	game_menu.kit_spec = my_spec
	game_menu.open()


## What Esc does, one thing per press (like WoW): drop a ground spell waiting for its click, stop the cast, drop the
## target, and with nothing left to cancel, open the menu.
static func esc_step(ground_pending: bool, casting: bool, has_target: bool) -> String:
	if ground_pending:
		return "ground"
	if casting:
		return "cast"
	return "target" if has_target else "menu"


func mine_spawn() -> Vector2:
	if _lesson_spawn != Vector2.INF:
		return _lesson_spawn
	var map := GameMap.get_map(client.map_id)
	var spawns: Array = map.spawns[my_team]
	var idx := 0
	var n := 0
	for r in _roster:
		if r.team == my_team:
			if r.id == my_id:
				idx = n
			n += 1
	var s: Dictionary = spawns[idx % spawns.size()]
	return Vector2(s.x, s.z)


func stop() -> void:
	_active = false
	set_capture(false)
	if client != null:
		for sig in [client.state_received, client.fx_received, client.server_error, client.match_ended]:
			for c in sig.get_connections():
				sig.disconnect(c.callable)
		for c in client.kill_received.get_connections():
			client.kill_received.disconnect(c.callable)


## Hides and captures the cursor while a mouse button drags the camera; restores it where it was.
func _begin_look(restore_at: Vector2) -> void:
	if _look or not capture_mouse:
		return
	_look = true
	_saved_mouse = restore_at  # where the button went down, not where the drag was detected a few pixels later
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


func _end_look() -> void:
	if not _look:
		return
	_look = false
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	Input.warp_mouse(_saved_mouse)


func set_capture(on: bool) -> void:  # kept for callers: leaving a match must always free the cursor
	if not on:
		_end_look()
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
		CursorKit.reset()


func _face_enemy() -> void:
	_face = PI if my_team == "red" else 0.0
	cam.yaw = _face
	cam.pitch = 0.16


# ---------------------------------------------------------------- network events

## Hit pause (ms) for a blow: every real blow I land holds the frame a beat, crits (mine or on me) longer, a kill
## longest. Damage ticks (under MIN_PAUSE_HIT) and other people's blows do not stop the screen: in a 3v3 pile that
## would stutter all the time.
const MIN_PAUSE_HIT := 15.0

static func hit_pause_ms(kind: String, crit: bool, by: int, target: int, me: int, amt := 0.0) -> float:
	if me < 0 or (by != me and target != me):
		return 0.0
	if kind == "death":
		return 150.0
	if kind == "interrupt":
		return 120.0 if by == me else 0.0  # your kick landed; being kicked yourself needs no extra sting
	if crit:
		return 90.0
	return 40.0 if by == me and amt >= MIN_PAUSE_HIT else 0.0


## How much a heal matters (0..1): a quarter of the target's health or more is the full weight.
static func heal_weight(amt: float, max_hp: float) -> float:
	return clampf(amt / maxf(max_hp, 1.0) / 0.25, 0.0, 1.0)


func _hit_pause(ms: float) -> void:
	ms *= float(SettingsStore.shared().get_value("hit_pause"))
	if ms > 0.0:
		_pause_until = maxf(_pause_until, _now_ms() + ms)


func _now_ms() -> float:
	return float(Time.get_ticks_msec())


func _unit_snap(s: Dictionary, id: int) -> Dictionary:
	for u in s.units:
		if u.id == id:
			return u
	return {}


func _on_state(s: Dictionary) -> void:
	if not _active:
		return
	var now := _now_ms()
	_state_ms = now
	var prev_phase: String = last_state.get("phase", "")
	last_state = s
	me = _unit_snap(s, my_id)
	if not me.is_empty() and not me.alive:
		controller.cancel_ground()
		_spectating = spectate_id(s.units, my_id, my_team, _spectating, false, _roster)
	else:
		_spectating = -1
	if s.phase == "prep" and prev_phase != "prep":
		_face_enemy()
	# Spell names over casters when a cast begins.
	for u in s.units:
		var v: UnitView = views.get(u.id)
		var casting: bool = u.cast != null
		if v != null and casting and not _prev_casting.get(u.id, false):
			audio.play("castStart", Vector2(u.x, u.z))
			var spec: Dictionary = Talents.kit(v.entry.cls, str(v.entry.get("spec", "")), v.entry.get("talents", [])).abilities[int(u.cast.slot)]
			hud.float_text(Vector3(u.x, world.h(u.x, u.z) + 3.2 * UnitView.VS, u.z), spec.name, Color("#ffe08a"), true)
		_prev_casting[u.id] = casting
	if prev_phase != "fight" and s.phase == "fight":
		audio.play("fight")
	if s.phase == "prep":
		var sec := ceili(s.phaseLeft / 1000.0)
		if sec != _last_prep_tick and sec <= 3:
			audio.play("tick")
		_last_prep_tick = sec
	if not me.is_empty():
		predictor.on_state(me, s.phase, now)
	# A new projectile turns its caster toward where it flies, so it leaves the hand in front, not from behind the back
	# (the body follows the camera; the shot goes to the target, which can be off to the side).
	for p in s.projs:
		if fx.has_proj(p.id):
			continue
		var caster: UnitView = null
		var best := 2.5
		var back := Vector2(p.vx, p.vz).normalized() * 0.6  # the server spawns it 0.6 m in front of its caster
		for hid in views:
			var cv: UnitView = views[hid]
			var dd := Vector2(cv.position.x - (p.x - back.x), cv.position.z - (p.z - back.y)).length()
			if cv.shown and cv.is_alive() and dd < best:
				best = dd
				caster = cv
		if caster != null and Vector2(p.vx, p.vz).length() > 0.01:
			caster.face_cast(atan2(p.vx, p.vz))
	var hand_list: Array = []
	for hid in views:
		var hv: UnitView = views[hid]
		if hv.shown and hv.is_alive():
			hand_list.append(hv.hand_position())
	fx.hands = hand_list
	fx.sync_projectiles(s.projs, now / 1000.0)
	fx.sync_aoes(s.aoes, now / 1000.0)
	fx.sync_traps(s.traps)
	fx.sync_powers(s.powers)
	var lesson = s.get("you", {}).get("lesson")
	if typeof(lesson) == TYPE_DICTIONARY:
		world.map.set_doors(int(lesson.get("d", 0)))
		world.sync_doors(int(lesson.get("d", 0)))
		world.sync_plates(int(lesson.get("a", 0)), int(lesson.get("p", 0)))
	world.map.apply_state(s.gates, s.ft)
	world.sync_state(s.gates, s.ft, now / 1000.0)
	hud.on_state(s, me, now)
	if practice_panel != null and now - _panel_ms > 180.0:
		_panel_ms = now
		practice_panel.update_meter(s.get("you", {}))
	hud.set_ping(client.rtt_ms if client.rtt_ms >= 0 and client.transport is PeerTransport else -1)


func _on_server_error(text: String) -> void:
	if _active and text.contains("cancelado"):
		gameplay_event.emit("cast_cancel")
	if _active:
		hud.error(text)
		audio.play("error")


func _on_end(msg: Dictionary) -> void:
	_pending_end = msg
	_end_at = _now_ms() + 2600.0


func _finish() -> void:
	if _pending_end.is_empty():
		return
	var end := _pending_end
	_pending_end = {}
	var rows: Array = []
	for r in _roster:
		var st := {}
		for s in end.stats:
			if int(s.id) == r.id:
				st = s
		rows.append({"name": r.name, "team": r.team, "cls": r.cls, "dmg": int(st.get("dmg", 0)), "kills": int(st.get("kills", 0)), "deaths": int(st.get("deaths", 0)), "heal": int(st.get("heal", 0)), "me": r.id == my_id})
	audio.play("win" if end.winner == my_team else "lose")
	finished.emit(end, rows)


const CC_WORDS := ["ATURDIDO", "OVEJA", "CONGELADO", "SILENCIADO", "ENRAIZADO", "ATERRORIZADO", "CEGADO", "CICLÓN"]
const CAST_SOUND := {
	"fireball": "fireball", "pyro": "pyro", "shot": "shot", "aimed": "aimed", "conc": "conc", "silence": "silence", "volley": "volley",
	"poly": "poly", "counter": "counter", "disengage": "disengage", "trap": "trapSet", "meteor": "meteorFall", "strike": "swing", "stab": "swing",
	"mortal": "heavySwing", "eviscerate": "heavySwing", "hamstring": "swing", "cheapshot": "heavySwing", "pummel": "interrupt", "kick": "interrupt",
	"charge": "charge", "shieldwall": "wall", "bladestorm": "storm", "smite": "smite", "pwshield": "shieldUp", "renew": "renew", "dispel": "dispel",
	"blind": "blind", "vanish": "vanish", "deathmark": "deathmark",
	"shadowbolt": "shadowbolt", "corruption": "corruption", "agony": "agony", "fear": "scream", "darkpact": "darkpact", "drainlife": "drainlife", "soulrot": "soulrot",
	"frostbolt": "frostbolt", "icelance": "icelance", "blizzard": "blizzard", "frostblink": "blink",
	"punch": "punch", "kiblast": "kiblast", "flashstep": "flashstep", "kiguard": "kiguard", "awaken": "awaken", "palm": "interrupt", "kiwave": "kiwave",
	"spark": "spark", "stunbolt": "stunbolt", "disarm": "disarm", "wardshield": "wardshield", "broom": "broom", "confuse": "confuse", "guardian": "guardian",
	"pass": "kick", "chip": "chip", "nutmeg": "dribble", "dribble": "dribble", "onetwo": "onetwo", "tackle": "interrupt", "golazo": "golazo",
	"slash": "slash", "tempest": "tempest", "windwall": "windwall", "sweep": "sweep", "flow": "flow", "upcut": "interrupt", "lastbreath": "lastbreath",
	"rifle": "rifle", "headshot": "headshot", "flashbang": "flashbang", "kevlar": "kevlar", "knife": "knife", "bash": "interrupt", "awp": "awp",
	"wrath": "wrath", "regrowth": "regrowth", "ironbark": "ironbark", "cyclone": "cyclone", "rejuv": "renew", "naturescure": "dispel", "tranquility": "tranquility",
	"crusader": "swing", "holylight": "heal", "hammer": "stunbolt", "blessing": "shieldUp", "layhands": "hymn", "cleanse": "dispel",
}


func _ability_icon(id: String) -> String:
	for cls in GameData.classes:
		for a in GameData.classes[cls].abilities:
			if a.id == id:
				return ""
	return ""


func _ability_spec(id: String) -> Dictionary:
	for cls in GameData.classes:
		for a in GameData.classes[cls].abilities:
			if a.id == id:
				return a
		for sid in GameData.spec_ids(cls):
			for a in GameData.abilities(cls, sid):
				if a.id == id:
					return a
	return {}


func _on_fx(list: Array) -> void:
	if not _active:
		return
	for f in list:
		_one_fx(f)


## A broken crate leaves the arena for good: unlike someone out of sight, there is nothing to keep selected.
func _target_gone(id: int) -> void:
	if controller.target == id:
		controller.target = -1


func _one_fx(f: Dictionary) -> void:
	var v: UnitView = views.get(int(f.id)) if f.has("id") else null
	var pos := Vector3.ZERO
	if v != null:
		pos = v.position
	var is_me: bool = f.has("id") and int(f.id) == my_id
	var p2 := Vector2(pos.x, pos.z)
	match f.k:
		"block":
			if v != null and v.shown:
				hud.float_text(pos + Vector3(0, 2.6 * UnitView.VS, 0), "BLOQUEADO", Color("#a4d9ff"), true)
				audio.play("absorb", p2)
		"hit":
			if f.get("dot", false):
				# periodic damage: the number only (no flash, impact, shake or sound; those strobe on every tick)
				if v != null and v.shown:
					hud.float_text(Vector3(f.x, world.h(f.x, f.z) + 2.3 * UnitView.VS, f.z), "-%d" % f.amt, Color("#ff6b6b") if v.entry.team == my_team else Color("#ffd27a"))
					# a soft puff of the school's colour with each tick: the burn visibly bites, without a flash
					var pal := SpellSchools.palette(SpellSchools.school_of(str(f.get("ability", ""))))
					fx.burst(Vector3(f.x, world.h(f.x, f.z) + 1.0 * UnitView.VS, f.z), 7, 2.2, pal.mid, 0.4, 0.38, -1.5)
				return
			var by: UnitView = views.get(int(f.get("by", -1)))
			var from := Vector2(by.position.x, by.position.z) if by != null else Vector2.INF
			var weapon := by != null and f.has("ability") and AudioBank.is_weapon(str(by.entry.cls), str(f.ability), str(by.entry.get("spec", "")))
			var shot := AudioBank.shot_hit(str(f.get("ability", ""))) if by != null else ""
			if v != null:
				v.flash(f.crit, from)
			var ally: bool = v != null and v.entry.team == my_team
			var color := Color("#ff6b6b") if ally else Color("#ffd27a")
			var wp := Vector3(f.x, world.h(f.x, f.z) + 2.3 * UnitView.VS, f.z)
			if f.crit:
				hud.float_text(wp + Vector3(0, 0.2, 0), "%d!" % f.amt, color, false, "crit")
			else:
				hud.float_text(wp, "-%d" % f.amt, color)
			if f.has("ability") and (v == null or v.shown):
				if weapon or shot != "":
					fx.weapon_hit(f.x, f.z, from, SpellSchools.school_of(str(f.ability)), f.crit or f.amt >= 40, shot == "")
				else:
					fx.hit_impact(f.x, f.z, str(f.ability), f.crit)
				if str(f.ability) == "soulrot" and f.amt >= 20:  # the opening hit, not the 8-point ticks
					fx.soulrot_burst(f.x, f.z)
			_hit_pause(hit_pause_ms("hit", f.crit, int(f.get("by", -1)), int(f.id) if f.has("id") else -1, my_id, float(f.amt)))
			if int(f.get("by", -1)) == my_id and (f.crit or f.amt >= MIN_PAUSE_HIT):
				cam.add_shake(0.3 if f.crit else (0.16 if f.amt >= 40 else 0.07))  # every real blow I land jolts the camera a little
			var school := SpellSchools.school_of(str(f.get("ability", "")))
			if is_me:
				audio.play("hitBlade" if weapon else (shot if shot != "" else ("hitMe" if school == "physical" else AudioBank.spell_hit(school))))
				cam.add_shake(0.6 if f.crit else 0.3)
				cam.kick(0.35 if f.crit else 0.12)
			else:
				audio.play("crit" if f.crit else ("hitBlade" if weapon else (shot if shot != "" else ("hit" if school == "physical" else AudioBank.spell_hit(school)))), Vector2(f.x, f.z), 70.0, int(f.get("by", -1)) == my_id)
		"healspell":
			if v != null and v.shown:
				fx.heal_spell(pos.x, pos.z, SpellSchools.school_of(str(f.get("ability", ""))))
				audio.play("healspell", p2)
		"heal":
			if v != null and v.shown:
				fx.heal(pos.x, pos.z)
				v.companion_react("heal")
				var w := heal_weight(float(f.amt), GameData.entry_max_hp(v.entry))
				# ticks of a heal over time stay small; a big heal pops like a crit
				hud.float_text(pos + Vector3(0, 2.4 * UnitView.VS, 0), "+%d" % f.amt, Color("#5cff8a"), w < 0.15, "bigheal" if w >= 0.5 else "heal")
				if is_me:
					hud.heal_glow(w)
				audio.play("heal", p2)
		"power":
			if v != null:
				var spec: Dictionary = GameData.powers[f.kind]
				fx.pickup(pos.x, pos.z, f.kind)
				hud.float_text(pos + Vector3(0, 3.3 * UnitView.VS, 0), spec.name, Color.WHITE, true)
				audio.play("power", p2)
				if is_me and f.kind != "heal":
					hud.error("%s: %s" % [spec.name, spec.desc])
		"absorb":
			if v != null:
				hud.float_text(pos + Vector3(0, 2.6 * UnitView.VS, 0), "ABSORBIDO", Color("#7fdbff"), true)
				audio.play("absorb", p2)
		"boom":
			fx.boom(f.x, f.z, f.r, f.kind)
			audio.play("bigBoom" if f.kind in ["meteor", "pyro"] else "boom", Vector2(f.x, f.z))
		"flash":
			fx.flash(f.x, f.z, f.r)
		"tempest":
			fx.tempest(f.x, f.z, f.dx, f.dz, f.r)
		"beam":
			fx.beam(f.x, f.z, f.dx, f.dz, f.r)
		"awaken":
			if v != null and v.shown:
				fx.awaken(pos.x, pos.z)
		"windwall":
			fx.windwall(f.x, f.z, f.dx, f.dz, f.hw, f.ms)
		"absorb_wall":
			fx.burst(Vector3(f.x, world.h(f.x, f.z) + 1.0, f.z), 8, 3.0, Color("#e8faff"), 0.3, 0.2, 0.0)
		"nova":
			fx.nova(f.x, f.z, f.r)
			audio.play("nova", Vector2(f.x, f.z))
		"blink":
			fx.blink(f.x0, f.z0, f.x1, f.z1)
			audio.play("blink", Vector2(f.x1, f.z1))
		"trap":
			fx.trap(f.x, f.z)
			audio.play("trapHit", Vector2(f.x, f.z))
		"interrupt":
			if v != null and v.shown:
				fx.shatter_cast(pos.x, pos.z, SpellSchools.school_of(str(f.get("ability", ""))))
			_my_kick = int(f.id) if int(f.get("by", -1)) == my_id else -1
			_hit_pause(hit_pause_ms("interrupt", false, int(f.get("by", -1)), int(f.id), my_id))
		"label":
			if v != null and v.shown:
				hud.float_text(pos + Vector3(0, 3.1 * UnitView.VS, 0), f.text, Color(str(f.color)), true)
			if f.text == "INTERRUMPIDO":
				audio.play("interrupt", p2, 70.0, _my_kick == int(f.id))
				_my_kick = -1
				if v != null and str(v.entry.get("dummy", "")) == "caster":
					gameplay_event.emit("interrupt")
			elif CC_WORDS.any(func(w): return f.text.contains(w)):
				if is_me:
					audio.play("ccMe")
				elif v != null and v.shown:
					audio.play("ccLand", p2)  # you hear your stun, sheep or root land, not only the ones on you
		"cast":
			if is_me:
				gameplay_event.emit("cast:%s" % str(f.ability))
				if SpellKinds.kind(_ability_spec(str(f.ability))) == "ground":
					gameplay_event.emit("ground_cast")
			if v != null and v.shown:
				if f.ability == "disengage":
					fx.dash(pos.x, pos.z)
				else:
					fx.cast_spark(pos.x, pos.z, f.ability, float(v.snap.get("rot", 0.0)))
					v.cast_gesture()
			# Ultimates are announced over the caster's head so everyone can read the fight.
			var aspec := _ability_spec(f.ability)
			if aspec.get("ult", false) and v != null and v.shown:
				hud.float_text(pos + Vector3(0, 3.4 * UnitView.VS, 0), str(aspec.name).to_upper(), Color("#ffd166"))
			if f.ability == "darkpact" and v != null and v.shown:
				fx.pact(pos.x, pos.z)
			if CAST_SOUND.has(f.ability) and (is_me or (v != null and v.shown)):
				audio.play(CAST_SOUND[f.ability], p2, 70.0, is_me)
		"trinket":
			if v != null and v.shown:
				fx.pickup(pos.x, pos.z, "crit")  # a golden flash where the controlled player broke free
				audio.play("power", p2)
		"breath":
			fx.breath(f.x, f.z, f.dx, f.dz, f.r)
			audio.play("dragonbreath", Vector2(f.x, f.z))
		"scream":
			fx.scream(f.x, f.z, f.r)
			audio.play("scream", Vector2(f.x, f.z))
		"hymn":
			fx.hymn(f.x, f.z, f.r)
			audio.play("hymn", Vector2(f.x, f.z))
		"charge":
			fx.charge(f.x0, f.z0, f.x1, f.z1)
			if is_me:
				cam.kick(0.5)
		"swing":
			if v != null:
				v.swing(f.heavy)
				v.swing_count += 1
				if v.shown:
					fx.slash(pos.x, pos.z, float(v.snap.get("rot", 0.0)), f.heavy, 1.0 if (v.swing_count % 2 == 0) else -1.0)
		"crate_break":
			_target_gone(int(f.id))
			fx.burst(Vector3(f.x, world.h(f.x, f.z) + 0.7, f.z), 22, 5.0, Color("#b98a55"), 0.55, 0.22, 9.0)
			audio.play("death", Vector2(f.x, f.z))
		"death":
			hud.mark_dead(int(f.id))
			_hit_pause(hit_pause_ms("death", false, int(f.get("by", -1)), int(f.id), my_id))
			if v != null:
				var school := SpellSchools.school_of(str(f.get("ability", "")))
				fx.death(pos.x, pos.z, school)
				v.die_by(school)
				var mine := is_me or int(f.get("by", -1)) == my_id
				audio.play("death", p2, 70.0, mine)
				if school != "physical":
					audio.play(AudioBank.spell_hit(school), p2, 70.0, mine)


# ---------------------------------------------------------------- input (WoW style)

func _on_frame_clicked(id: int) -> void:
	if not me.is_empty() and not me.alive and views.has(id) and views[id].entry.team == my_team and views[id].is_alive():
		_spectating = id
		return
	_select(id)


## F1 / F2 / F3: 0 = yourself (the healer's most needed target), 1.. = your allies in the party frames' order.
func _select_party(i: int) -> void:
	var ids := party_order(hud.ally_ids(), my_id)
	if i < ids.size():
		_select(ids[i])


## You first, then your allies (roster order).
static func party_order(team_ids: Array, me: int) -> Array:
	return [me] + team_ids.filter(func(id): return id != me)


func _select(id: int) -> void:
	controller.select(id)
	hud.set_friend(id if _team_of(id) == my_team else -1)
	audio.play("tick")


func _team_of(id: int) -> String:
	for r in _roster:
		if r.id == id:
			return r.team
	return ""


## Unit under the cursor: anywhere on its body (feet to top of the head), nearest to the camera first.
func _unit_at(mouse: Vector2) -> int:
	var cands: Array = []
	for id in views:
		var v: UnitView = views[id]
		if id == my_id or not v.shown or not v.is_alive():
			continue
		var feet := v.position
		var head := v.position + Vector3(0, 2.4 * UnitView.VS, 0)
		if cam.is_position_behind(feet) or cam.is_position_behind(head):
			continue
		var depth := cam.global_position.distance_to(v.position + Vector3(0, 1.1 * UnitView.VS, 0))
		cands.append(ClickPicker.body(id, cam.unproject_position(feet), cam.unproject_position(head), depth, PICK_MIN_RADIUS))
	return ClickPicker.pick(cands, mouse)


var _held_actions := {}

func _input(event: InputEvent) -> void:
	if not _active:
		return
	if game_menu != null and game_menu.visible:
		# The menu has the input: a key being rebound in Teclas takes it (Esc there = no key); otherwise Esc / Start
		# close it and everything else goes to its buttons and sliders.
		if game_menu.capture_key(event):
			get_viewport().set_input_as_handled()
			return
		if event.is_pressed() and not event.is_echo() and ((event is InputEventKey and event.keycode == KEY_ESCAPE) or (event is InputEventJoypadButton and event.button_index == JOY_BUTTON_START)):
			get_viewport().set_input_as_handled()
			game_menu.close()
		return
	if event is InputEventJoypadButton and event.pressed and event.button_index == JOY_BUTTON_START:
		get_viewport().set_input_as_handled()
		open_menu()
		return
	if event is InputEventKey and event.keycode in [KEY_ENTER, KEY_KP_ENTER]:
		_release_gameplay()
		return
	if _typing():
		_release_gameplay()
		return
	if event is InputEventJoypadMotion or event is InputEventJoypadButton:
		_pad = event.device
	if event is InputEventMouseMotion:
		if event.relative.length() > 1.0: _pad_aim = false
		if _look:
			cam.look(event.relative)
		else:
			for b in [MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT]:
				if _press.has(b) and not _dragged.get(b, false) and InputLogic.is_drag(_press[b], event.position):
					_dragged[b] = true
					gameplay_event.emit("cam_rmb" if b == MOUSE_BUTTON_RIGHT else "cam_lmb")
					_begin_look(_press[b])
		return
	if event is InputEventKey and event.echo: return
	if not (event is InputEventKey or event is InputEventMouseButton or event is InputEventJoypadButton): return
	if event is InputEventKey and event.pressed:
		var k := event as InputEventKey
		if k.keycode == KEY_ESCAPE and binding:
			get_viewport().set_input_as_handled()
			_bind_hovered("")  # Esc in keybinding mode: unbinds the button under the mouse
			return
		# Keyboard actions (abilities, trinket, macros, allies...) live in Keybinds (rebindable from the bar, like
		# Bartender); ControlBindings keeps movement, the mouse buttons and the controller.
		var name := Keybinds.event_name(k)
		var kb_action := keybinds.action_for(name)
		if binding and kb_action != "bind_mode" and k.keycode != KEY_ESCAPE:
			get_viewport().set_input_as_handled()
			_bind_hovered(name)
			return
		if kb_action == "" and k.shift_pressed and not k.ctrl_pressed and not k.alt_pressed:
			kb_action = keybinds.action_for(OS.get_keycode_string(k.keycode))  # Shift held (often an ability key) + a plain key
			if kb_action.begins_with("slot_") and _cast_on_focus(_bar_slot(int(kb_action.substr(5)))):
				get_viewport().set_input_as_handled()
				return  # Shift + an ability key: on your focus, without changing your target
		if kb_action != "":
			get_viewport().set_input_as_handled()
			_do_action(kb_action)
			return
	var bindings := ControlBindings.new()
	var action := bindings.action(event)
	if event is InputEventKey and action in KEYBINDS_OWNED:
		action = ""  # on the keyboard these belong to Keybinds
	var token := ControlBindings.token_for(event)
	if not event.is_pressed(): _held_actions.erase(token)
	if event is InputEventMouseButton:
		if event.pressed and ((chat != null and chat.blocks_mouse(event.position)) or (hud != null and hud.blocks_mouse(event.position))): return
		if event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
			_on_mouse_button(event)
			return
	if action == "": return
	if event.is_pressed(): _held_actions[token] = action
	_pad_aim = event is InputEventJoypadButton
	if action in ["orbit", "look"]:
		var mouse := InputEventMouseButton.new()
		mouse.button_index = MOUSE_BUTTON_LEFT if action == "orbit" else MOUSE_BUTTON_RIGHT
		mouse.pressed = event.is_pressed()
		mouse.position = event.position if event is InputEventMouseButton else get_viewport().get_mouse_position()
		_on_mouse_button(mouse)
		return
	if not event.is_pressed(): return
	get_viewport().set_input_as_handled()
	if action.begins_with("slot_"):
		_cast(_bar_slot(int(action.trim_prefix("slot_"))))
		return
	match action:
		"cancel":
			match esc_step(controller.pending_ground >= 0, not me.is_empty() and me.get("cast") != null, controller.target >= 0):
				"ground":
					controller.cancel_ground()
				"cast":
					client.send_stop_cast()  # Esc cancels the cast in progress (movement and jumping do too)
				"target":
					controller.clear_target()
					hud.set_friend(-1)
				"menu":
					if event is InputEventKey:  # the controller opens it with Start
						open_menu()
		"target":
			_cycle_target()
		"jump":
			if event is InputEventJoypadButton and controller.pending_ground >= 0: _confirm_ground()
			else: _jump()
		"mute":
			hud.error("Sonido apagado" if audio.toggle_mute() else "Sonido activado")
		"ally":
			var ids := hud.ally_ids()
			if not ids.is_empty(): _select(ids[(ids.find(controller.target) + 1) % ids.size()])
		"face":
			_face_toward(controller.target)
		"ally_0", "ally_1", "ally_2":
			_select_party(int(action.trim_prefix("ally_")))


## A key binding's action (see Keybinds.ACTIONS).
## The ability on a bar button: `slot_N` actions name the button, casts use the canonical slot.
func _bar_slot(pos: int) -> int:
	return BarLayout.shared().slot_at(Talents.key(my_cls, my_spec), pos)


func _do_action(action: String) -> void:
	if action.begins_with("slot_"):
		_cast(_bar_slot(int(action.substr(5))))
	elif action.begins_with("macro_"):
		if MacroStore.ENABLED:
			run_macro(int(action.substr(6)) - 1)
	elif action == "focus":
		_toggle_focus()
	elif action == "self":
		_select_party(0)
	elif action.begins_with("ally_"):
		_select_party(int(action.substr(5)))
	else:
		match action:
			"trinket":
				client.send_trinket()
				gameplay_event.emit("trinket")
			"jump":
				_jump()
			"target_next":
				_cycle_target()
			"mute":
				hud.error("Sonido apagado" if audio.toggle_mute() else "Sonido activado")
			"bind_mode":
				set_binding(not binding)


# ---------------------------------------------------------------- keybinding mode (like Bartender's)

## On: hovering a button of the bar (abilities, trinket, macros) and pressing a key binds it; Esc unbinds; the same
## toggle key leaves.
func set_binding(on: bool) -> void:
	binding = on
	hud.set_binding(on)
	if not on:
		keybinds.save()
		gameplay_event.emit("bind_mode_off")


func _bind_hovered(key: String) -> void:
	var action := hud.hovered_action()
	if action == "":
		hud.error("Pasá el mouse por un botón de la barra y apretá la tecla")
		return
	var lost := keybinds.bind(action, key)
	keybinds.save()
	hud.refresh_keys()
	if key == "":
		hud.error("%s: sin tecla" % Keybinds.action_label(action))
	elif lost != "":
		hud.error("%s → %s (se la sacó a %s)" % [Keybinds.action_label(action), key, Keybinds.action_label(lost)])
	else:
		hud.error("%s → %s" % [Keybinds.action_label(action), key])


func _typing() -> bool:
	var focus := get_viewport().gui_get_focus_owner()
	return (chat != null and chat.typing()) or focus is LineEdit or focus is TextEdit


func _release_gameplay() -> void:
	_held_actions.clear()
	_lmb = false
	_rmb = false
	_press.clear()
	_dragged.clear()
	controller.queued.clear()
	_end_look()
	if client != null: _send_input(Vector2.ZERO, _now_ms())


func _pad_stick(x_axis: int, y_axis: int) -> Vector2:
	if _pad < 0 or not Input.get_connected_joypads().has(_pad):
		return Vector2.ZERO
	return InputLogic.stick(Vector2(Input.get_joy_axis(_pad, x_axis), Input.get_joy_axis(_pad, y_axis)))


func _on_mouse_button(event: InputEventMouseButton) -> void:
	var b: int = event.button_index
	if chat != null and event.pressed and chat.blocks_mouse(event.position):
		return
	if hud != null and event.pressed and hud.blocks_mouse(event.position):
		return  # a click on the practice panel / tutorial card is not a click on the world
	if b == MOUSE_BUTTON_WHEEL_UP and event.pressed:
		cam.zoom(-0.35)
		gameplay_event.emit("zoom")
		return
	if b == MOUSE_BUTTON_WHEEL_DOWN and event.pressed:
		cam.zoom(0.35)
		gameplay_event.emit("zoom")
		return
	if b != MOUSE_BUTTON_LEFT and b != MOUSE_BUTTON_RIGHT:
		return
	if event.pressed:
		# Ground spell waiting for a click: left places it, right cancels.
		if controller.pending_ground >= 0:
			if b == MOUSE_BUTTON_LEFT:
				_confirm_ground()
			else:
				controller.cancel_ground()
			get_viewport().set_input_as_handled()
			return
		_press[b] = event.position
		_dragged[b] = false
		if b == MOUSE_BUTTON_LEFT:
			_lmb = true
		else:
			_rmb = true
		return
	# released
	var was_drag: bool = _dragged.get(b, false)
	var had_press := _press.has(b)
	_press.erase(b)
	_dragged.erase(b)
	if b == MOUSE_BUTTON_LEFT:
		_lmb = false
	else:
		_rmb = false
	if not _lmb and not _rmb:
		_end_look()
	if had_press and not was_drag:
		_click(b, event.position)


## A click that did not become a drag: left selects, right selects and (melee/hunter) starts the auto-attack.
func _click(button: int, pos: Vector2) -> void:
	var id := _unit_at(pos)
	if id < 0:
		return
	if button == MOUSE_BUTTON_LEFT:
		_select(id)
		if _team_of(id) != my_team:
			gameplay_event.emit("click_target")
		return
	var res := controller.right_click_unit(id, _ctx())
	_select(id)
	if _team_of(id) != my_team:
		_face_toward(id)
	_apply_auto(res.auto)


func _face_toward(id: int) -> void:
	var v: UnitView = views.get(id)
	if v == null:
		return
	var d := Vector2(v.position.x - predictor.m.x, v.position.z - predictor.m.z)
	if d.length() > 0.1:
		_face = atan2(d.x, d.y)
		cam.yaw = _face


func _apply_auto(mode: String) -> void:
	if mode == "start":
		client.send_target(controller.target)
		client.send_auto(true, controller.target)
	elif mode == "stop":
		client.send_auto(false)


func _confirm_ground() -> void:
	var res := controller.confirm_ground(_ground_point, _ctx())
	if not res.msg.is_empty():
		client.send_cast(res.msg)


func _ctx() -> Dictionary:
	var units := []
	for id in views:
		var v: UnitView = views[id]
		if v.snap.is_empty():
			continue
		units.append({"id": id, "team": v.entry.team, "x": v.position.x, "z": v.position.z, "alive": v.snap.alive, "visible": v.shown,
			"hp": float(v.snap.hp) / GameData.entry_max_hp(v.entry),
			"incap": v.snap.cc.has("incap")})
	var map := world.map
	return {
		"now": _now_ms(), "alive": not me.is_empty() and me.alive, "phase": last_state.get("phase", ""), "units": units,
		"pos": Vector2(predictor.m.x, predictor.m.z), "fwd": Vector2(sin(_face), cos(_face)), "my_id": my_id,
		"cast": me.get("cast"), "mouse_ground": _ground_point, "auto_on": bool(last_state.get("you", {}).get("auto", false)),
		"los": func(a: Vector2, b: Vector2) -> bool: return Rules.has_los(map, {"x": a.x, "z": a.y}, {"x": b.x, "z": b.y}),
	}


func _cycle_target_quiet() -> bool:
	return controller.cycle_target(_ctx())


func _cycle_target() -> void:
	if not me.is_empty() and not me.alive:
		_spectating = spectate_id(last_state.units, my_id, my_team, _spectating, true, _roster)
		return
	if not controller.cycle_target(_ctx()):
		hud.error("No hay enemigos a la vista")
	else:
		audio.play("tick")
		gameplay_event.emit("tab_target")


func _jump() -> void:
	# The jump is real physics (Rules.step_mover): it starts here at once and the server runs the same arc.
	if me.is_empty() or last_state.is_empty() or not Rules.can_walk_in(str(last_state.phase)) or not predictor.jump(me):
		return
	client.send_jump()
	gameplay_event.emit("jumped")


# ---------------------------------------------------------------- macros (see Macro)

## Runs macro `i`: focus commands at once, /cast lines in order (off-GCD ones together, the rest chained after the
## global cooldown), /castsequence one step per press.
func run_macro(i: int) -> void:
	if me.is_empty():
		return
	var m := Macro.parse(str(macros.macros[i].text), my_cls, my_spec)  # lines naming another class's ability are skipped
	var now := _now_ms()
	var casts: Array = []  # [slot, unit id or -2]
	for line in m.lines:
		match line.cmd:
			"focus":
				if controller.target >= 0:
					controller.set_focus(controller.target)
					hud.error("Foco: %s" % _unit_name(controller.target))
					gameplay_event.emit("focus_set")
			"clearfocus":
				controller.set_focus(-1)
			"target":
				if line.arg == "focus" and controller.focus >= 0:
					_select(controller.focus)
			"stopcasting":
				if me.get("cast") != null:
					client.send_stop_cast()
			"cast":
				casts.append([int(line.slots[0]), _macro_unit(line.at)])
			"castsequence":
				var step: int = _seq_step.get(i, 0) if now - float(_seq_at.get(i, -1e9)) < Macro.RESET_MS else 0
				casts.append([int(line.slots[step % line.slots.size()]), _macro_unit(line.at)])
				_seq_step[i] = (step + 1) % line.slots.size()
				_seq_at[i] = now
	_macro_chain = []
	var gcd_used := false
	for c in casts:
		var on_gcd := ArenaMatch.on_gcd(controller.ability(c[0]))
		if on_gcd and gcd_used:
			_macro_chain.append(c)  # waits for the global cooldown, then goes out (poll below)
			continue
		var sent := _cast_on(c[0], c[1])
		if sent:
			gameplay_event.emit("macro_cast")
		if sent and on_gcd:
			gcd_used = true


## -2: the normal target; the focus id (or -1 when there is none); yourself.
func _macro_unit(at: String) -> int:
	match at:
		"focus": return controller.focus if not controller.focus_unit(_ctx()).is_empty() else -1
		"player": return my_id
	return -2


func _macro_chain_poll(now: float) -> void:
	if _macro_chain.is_empty() or me.get("cast") != null:
		return
	var c: Array = _macro_chain[0]
	if now >= float(controller.ready_at[c[0]]) - 30.0:
		_macro_chain.pop_front()
		_cast_on(c[0], c[1])


func _unit_name(id: int) -> String:
	for r in _roster:
		if int(r.id) == id:
			return str(r.name)
	return "?"


## Focus key: your target becomes your focus (Shift + an ability key casts on it); on the focus itself or with nothing
## selected it clears it.
func _toggle_focus() -> void:
	if controller.target < 0 or controller.target == controller.focus:
		if controller.focus >= 0:
			controller.set_focus(-1)
			hud.error("Sin foco")
		return
	controller.set_focus(controller.target)
	hud.error("Foco: %s · Shift + poder para lanzárselo" % _unit_name(controller.target))
	gameplay_event.emit("focus_set")


## Shift + an ability key with a focus that is still there: the ability goes to the focus. False (nothing sent and no
## focus to use) lets the key cast on the normal target instead.
func _cast_on_focus(slot: int) -> bool:
	if me.is_empty() or controller.focus < 0 or controller.focus_unit(_ctx()).is_empty():
		return false
	if _cast_on(slot, controller.focus):
		gameplay_event.emit("focus_cast")
	return true


## _cast on a given unit (-2: the normal target). Returns whether a cast went out.
func _cast_on(slot: int, unit: int) -> bool:
	if unit == -2:
		return _cast(slot)
	if me.is_empty():
		return false
	var res := controller.try_cast_on(slot, _ctx(), unit)
	if res.error != "":
		hud.error(res.error)
		audio.play("error")
	if not res.msg.is_empty():
		client.send_cast(res.msg)
		return true
	return false


func _cast(slot: int) -> bool:
	if me.is_empty():
		return false
	var res := controller.try_cast(slot, _ctx())
	if res.error != "":
		hud.error(res.error)
		audio.play("error")
	if res.auto != "":
		_apply_auto(res.auto)
	if res.pending_ground:
		hud.error("Stick derecho: apuntar · A: colocar · R3: cancelar" if _pad_aim else "Clic izquierdo para colocar · clic derecho o Esc para cancelar")
	if not res.msg.is_empty():
		client.send_cast(res.msg)
		if predictor.predict_movement(controller.ability(slot), res.aim_dir, me, world.map, _now_ms()):
			cam.kick(0.6)
		return true
	return false


func _make_reticle() -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	mi.mesh = MeshBuilder.ring(0.88, 1.0, 48)
	var m := StandardMaterial3D.new()
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	m.cull_mode = BaseMaterial3D.CULL_DISABLED
	m.albedo_color = Color(1.0, 0.8, 0.3, 0.9)
	m.no_depth_test = true
	mi.material_override = m
	mi.visible = false
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	return mi


## World point under the cursor (ground), clamped to the pending spell's range.
func _mouse_ground(mouse: Vector2) -> Vector2:
	var origin := cam.project_ray_origin(mouse)
	var dir := cam.project_ray_normal(mouse)
	var hit = cam.march_ground(origin, dir, 120.0, world)
	var p := Vector2(predictor.m.x, predictor.m.z) + Vector2(sin(_face), cos(_face)) * 10.0
	if hit != null:
		p = Vector2(hit.x, hit.z)
	return p


# ---------------------------------------------------------------- frame

var _scale := 1.0
var _base_scale := 1.0


## Applies a quality level at the window's real pixel size (Retina windows render 3D below native and upscale).
func _apply_level(level: String) -> void:
	var q := Quality.effective(level, Vector2i(get_window().size))
	_base_scale = float(q.scale)
	_scale = _base_scale
	world.apply_quality(q)
	fx.apply_quality(q)
	DotFx.particles = float(q.get("particles", 1.0))


func _process(delta: float) -> void:
	if not _active:
		return
	var dt := minf(delta, 0.05)
	var now := _now_ms()
	_fps_t += AutoQuality.real_delta(delta, Engine.time_scale)
	_fps_n += 1
	if _fps_t >= 1.0:
		if gfx_choice == "auto":
			var fps := roundi(_fps_n / _fps_t)
			var target := 90 if DisplayServer.screen_get_refresh_rate() > 100.0 else 60
			var sc := _auto.step_scale(fps, now, _scale, _base_scale, target)
			if sc != _scale:
				_scale = sc
				world.set_render_scale(_scale, Quality.upscaler_for(OS.get_name(), _scale))
			elif _auto.at_floor(_scale):
				var lvl := _auto.feed(fps, now, gfx_level)
				if lvl != gfx_level:
					gfx_level = lvl
					_apply_level(lvl)
					hud.error("Bajé los gráficos a %s para que ande más fluido" % lvl)
		_fps_t = 0.0
		_fps_n = 0
	if not _pending_end.is_empty() and now >= _end_at:
		_finish()
		return
	var t := now / 1000.0
	if last_state.is_empty() or client == null:
		return
	# Other players: interpolated; me: predicted.
	var sample := client.buffer.sample(now)
	for id in views:
		var v: UnitView = views[id]
		if sample.has(id):
			v.apply(sample[id])
		else:
			v.set_hidden()
			hud.hide_plate(id)
	var my_view: UnitView = views[my_id]
	if demo_target and not me.is_empty() and controller.target < 0 and last_state.phase == "fight" and _cycle_target_quiet():
		var r := controller.right_click_unit(controller.target, _ctx())
		_apply_auto(r.auto)
	if not me.is_empty():
		var held := _held_actions.values()
		var km := InputLogic.keyboard_move(held.has("forward"), held.has("back"), held.has("left"), held.has("right"), _rmb, _lmb, held.has("strafe_left"), held.has("strafe_right"))
		var typing := _typing()
		var swap: bool = SettingsStore.shared().get_value("swap_sticks")
		var stick := _pad_stick(JOY_AXIS_RIGHT_X if swap else JOY_AXIS_LEFT_X, JOY_AXIS_RIGHT_Y if swap else JOY_AXIS_LEFT_Y) if not typing else Vector2.ZERO
		var look := _pad_stick(JOY_AXIS_LEFT_X if swap else JOY_AXIS_RIGHT_X, JOY_AXIS_LEFT_Y if swap else JOY_AXIS_RIGHT_Y) if not typing else Vector2.ZERO
		if typing:
			km = {"fwd": 0, "strafe": 0, "turn": 0}
			_release_gameplay()
		elif stick != Vector2.ZERO or look != Vector2.ZERO:
			_pad_aim = true
			cam.yaw -= look.x * InputLogic.TURN_RATE * dt
			_face = cam.yaw
			if controller.pending_ground >= 0:
				_ground_distance = clampf(_ground_distance - look.y * 15.0 * dt, 1.0, 40.0)
			else:
				cam.pitch = clampf(cam.pitch + look.y * dt, -0.2, 1.2)
		if drive_bot:
			cam.yaw += sin(t * 0.7) * 0.02
			_face = cam.yaw
			km = {"fwd": 1, "strafe": 0, "turn": 0}
		var turn: float = km.turn * InputLogic.TURN_RATE * dt
		_face += turn
		if _rmb and not drive_bot:
			_face = cam.yaw  # mouselook: the character faces where the camera looks
		else:
			cam.yaw += turn
		cam.yaw = InputLogic.follow_yaw(cam.yaw, _face, dt, km.fwd != 0 or km.strafe != 0, _lmb or _rmb)
		var input := InputLogic.move_vector(km.fwd, km.strafe, _face)
		if input == Vector2.ZERO and stick != Vector2.ZERO:
			input = InputLogic.move_vector(-stick.y, stick.x, cam.yaw)
		if drive_bot:
			input = _drive_step(now, t)
		if not me.alive:
			input = Vector2.ZERO
		var age := minf(0.1, (now - _state_ms) / 1000.0)
		predictor.step(dt, input, me, my_cls, str(last_state.phase), world.map, age, now, _face)
		my_view.drive(predictor.m.x, predictor.m.z, predictor.m.vx, predictor.m.vz, predictor.m.y, predictor.m.air)
		my_view.apply({"x": predictor.m.x, "z": predictor.m.z, "rot": _face, "unit": me})
		my_view.facing_override = _face if (me.alive and not me.cc.has("stun") and not me.cc.has("incap")) else NAN

		# Spectate a living ally while dead.
		var focus := Vector2(predictor.m.x, predictor.m.z)
		var focus_y: float = predictor.m.y
		var observed := ""
		if not me.alive and views.has(_spectating):
			var v: UnitView = views[_spectating]
			if v.is_alive() and v.shown:
				focus = Vector2(v.position.x, v.position.z)
				focus_y = v.position.y
				observed = v.entry.name
		hud.set_spectator(not me.alive, observed)
		cam.chase(focus.x, focus.y, dt, world, false, focus_y)
		my_view.set_near_hidden(cam.too_close() and me.alive)
		audio.listener = focus
		_aim_and_target(focus, now)
		_send_input(input, now)
		var q := controller.poll_queue(now, me.get("cast") != null)
		if q >= 0 and not typing:
			if controller.queued_on == -2:
				_cast(q)
			else:
				_cast_on(q, controller.queued_on)
		if not typing:
			_macro_chain_poll(now)
		_hud_frame(focus, now, dt)
	# Hit pause: bodies, animations and effects hold for a few frames; the camera, HUD and positions keep going.
	var paused := now < _pause_until
	if paused != _paused:
		_paused = paused
		fx.freeze(paused)
		for id in views:
			views[id].freeze(paused)
	var vdt := 0.0 if paused else dt
	for id in views:
		var v: UnitView = views[id]
		v.near_camera = v.shown and (v.position + Vector3(0, 1.4, 0)).distance_to(cam.global_position) < 2.6  # measured from the head/hat, which is what fills the screen
		v.update(vdt, t)
		hud.update_plate(id, v, cam, id == controller.target, id == _hover)
	_warlock_fx(vdt, t)
	fx.update(vdt, t)
	world.update(dt, t)
	hud.tick(now, AutoQuality.real_delta(delta, Engine.time_scale), cam)


## Continuous shadow-school visuals: per-curse ticks on victims, fear wisps, Drain Life beams caster -> target.
var _curse_clock := {}

func _warlock_fx(dt: float, t: float) -> void:
	var beams: Array = []
	for id in views:
		var v: UnitView = views[id]
		if not v.shown or v.snap.is_empty() or not v.snap.alive:
			continue
		var cc: Dictionary = v.snap.cc
		for key in ["corruption", "agony", "soulrot"]:
			if cc.has(key):
				var k := "%d:%s" % [id, key]
				_curse_clock[k] = float(_curse_clock.get(k, 0.0)) - dt
				if _curse_clock[k] <= 0.0:
					_curse_clock[k] = 0.5
					fx.curse_pulse(v.position.x, v.position.z, key)
		if cc.has("fear"):
			var kf := "%d:fear" % id
			_curse_clock[kf] = float(_curse_clock.get(kf, 0.0)) - dt
			if _curse_clock[kf] <= 0.0:
				_curse_clock[kf] = 0.2
				fx.fear_wisps(v.position.x, v.position.z)
		var c = v.snap.cast
		if c != null and v.entry.cls == "warlock":
			var abil: Array = GameData.abilities("warlock", "")
			var slot := int(c.slot)
			if slot >= 0 and slot < abil.size() and abil[slot].id == "drainlife" and views.has(int(c.get("tid", -1))):
				var tv: UnitView = views[int(c.tid)]
				if tv.shown:
					beams.append({"id": id, "from": v.position + Vector3(0, 1.2 * UnitView.VS, 0), "to": tv.position + Vector3(0, 1.0 * UnitView.VS, 0)})
	fx.set_beams(beams, t)


func _drive_step(now: float, t: float) -> Vector2:
	if now >= _drive_cast_at:
		_drive_cast_at = now + 280.0
		var slot := randi() % int(GameData.C.SLOT_COUNT)
		_cast(slot)
		if controller.pending_ground >= 0:
			_ground_point = Vector2(predictor.m.x, predictor.m.z) + Vector2(sin(_face), cos(_face)) * 8.0
			_confirm_ground()
	if now >= _drive_tab_at:
		_drive_tab_at = now + 1500.0
		_cycle_target()
		var ids := hud.ally_ids()
		if randf() < 0.3 and not ids.is_empty():
			_select(ids[randi() % ids.size()])
	if now >= _drive_jump_at:
		_drive_jump_at = now + 2500.0
		_jump()
	return Vector2(sin(_face + sin(t) * 1.2), cos(_face + sin(t) * 1.2))


## Hover/cursor, ground reticle, target sync, selection visuals (called every frame while alive).
func _aim_and_target(_focus: Vector2, now: float) -> void:
	var mouse := get_viewport().get_mouse_position()
	var ctx := _ctx()
	controller.maintain_target(ctx)
	_hover = _unit_at(mouse) if not _look and controller.pending_ground < 0 else -1
	var rel := ""
	var dist := 0.0
	var reach := 0.0
	if _hover >= 0:
		var hv: UnitView = views[_hover]
		rel = "friend" if _team_of(_hover) == my_team else "enemy"
		dist = Vector2(hv.position.x - predictor.m.x, hv.position.z - predictor.m.z).length()
		var basic := controller.ability(0)
		reach = float(basic.range) + 1.0 if rel == "enemy" else 25.0
	CursorKit.refit(Vector2(get_window().size))
	CursorKit.set_kind(CursorKit.kind_for(rel, dist, reach, controller.pending_ground >= 0))
	# Ground reticle for AoE placement.
	if controller.pending_ground >= 0:
		var spec := controller.ability(controller.pending_ground)
		var p := _mouse_ground(mouse)
		var pos := Vector2(predictor.m.x, predictor.m.z)
		if _pad_aim:
			p = pos + Vector2(sin(_face), cos(_face)) * _ground_distance
		if spec.range > 0 and p.distance_to(pos) > spec.range:
			p = pos + (p - pos).normalized() * spec.range
		_ground_point = p
		var r: float = spec.get("aoe", 1.5) if spec.get("aoe", 0.0) > 0 else 1.5
		_reticle.visible = true
		_reticle.position = Vector3(p.x, world.h(p.x, p.y) + 0.25, p.y)
		_reticle.scale = Vector3(r, 1, r) * (1.0 + 0.05 * sin(now * 0.012))
	else:
		_reticle.visible = false
	if controller.target != _sent_target or now - _last_target_sync > 1000.0:
		_sent_target = controller.target
		_last_target_sync = now
		client.send_target(controller.target)
	for id in views:
		var v: UnitView = views[id]
		var mode := ""
		if id == controller.target:
			mode = "friend" if _team_of(id) == my_team else "lock"
		elif id == controller.focus:
			mode = "focus"
		elif id == _hover:
			mode = "hover"
		v.set_targeted(mode)
	hud.show_target_arrow(controller.target, views, cam)


func _send_input(input: Vector2, now: float) -> void:
	var fwd := Vector2(sin(_face), cos(_face))
	var aim := Vector2(predictor.m.x, predictor.m.z) + fwd * 30.0
	var l := _last_sent
	if input.x != l.dx or input.y != l.dz or Vector2(aim.x - l.ax, aim.y - l.az).length() > 0.3 or now - l.at > 120.0:
		client.send_input(input.x, input.y, aim.x, aim.y)
		_last_sent = {"dx": input.x, "dz": input.y, "ax": aim.x, "az": aim.y, "at": now}


func _hud_frame(focus: Vector2, now: float, _dt: float) -> void:
	var local := Vector2(predictor.m.x, predictor.m.z)
	var fighting: bool = last_state.phase == "fight"
	var bush := Rules.bush_at(world.map, local.x, local.y)
	world.reveal_around(local.x, local.y, bush, cam.global_position)
	var hz := Rules.hazard_at(world.map, local.x, local.y)
	var in_well: bool = fighting and me.alive and not hz.is_empty()
	var burning: bool = in_well and hz.dps > 0
	var healing: bool = in_well and hz.hps > 0
	var text := ""
	if not me.alive:
		text = "Caíste — mirando a tus aliados"
	elif burning:
		text = "¡Te estás quemando en el magma!"
	elif healing:
		text = "El pozo lunar te cura"
	elif bush >= 0:
		text = "Oculto entre la vegetación"
	hud.status(text, burning)
	_target_frame(local)
	_focus_frame()


func _focus_frame() -> void:
	var v: UnitView = views.get(controller.focus)
	if v == null or v.snap.is_empty() or not v.snap.alive:
		hud.show_focus({})
		return
	hud.show_focus({"name": v.entry.name, "friend": v.entry.team == my_team, "hp": float(v.snap.hp), "max_hp": GameData.entry_max_hp(v.entry),
		"cast": v.snap.cast, "lost": not v.shown})


func _target_frame(local: Vector2) -> void:
	var v: UnitView = views.get(controller.target)
	if v == null or v.snap.is_empty():
		hud.show_target({})
		return
	var s: Dictionary = v.snap
	var spec: Dictionary = GameData.classes[v.entry.cls]
	var basic := controller.ability(0)
	var d := Vector2(v.position.x - local.x, v.position.z - local.y).length()
	var in_sight := Rules.has_los(world.map, {"x": local.x, "z": local.y}, {"x": v.position.x, "z": v.position.z})
	var status := ""
	var kind := ""
	if not me.is_empty() and me.alive:
		if not v.shown:
			status = "Lo perdiste de vista"
			kind = "warn"
		elif d > basic.range + 1:
			status = "Fuera de alcance: acercate (%d / %d m)" % [roundi(d), roundi(basic.range)]
			kind = "bad"
		elif not in_sight:
			status = "Sin línea de visión"
			kind = "warn"
		else:
			status = ("Atacando con %s" % basic.name) if basic.get("auto", false) and bool(last_state.get("you", {}).get("auto", false)) else ("A tiro: clic derecho o tecla 1 para atacar" if basic.get("auto", false) else "A tiro: usá tus hechizos (%s)" % controller.ability(0).name)
			kind = "good"
	var friend: bool = v.entry.team == my_team
	if friend:
		status = ""
		kind = ""
	hud.show_target({
		"friend": friend, "name": v.entry.name, "cls": v.entry.cls, "no_portrait": str(v.entry.get("dummy", "")) == "crate", "hp": float(s.hp), "max_hp": GameData.entry_max_hp(v.entry), "cast": s.cast,
		"effects": Effects.debuffs_of(s.cc) + Effects.buffs_of(s.buffs), "dist": ("%d m" % roundi(d)) if v.shown else "fuera de vista",
		"status": status, "status_kind": kind, "lost": not v.shown,
	})
