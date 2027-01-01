extends SceneTree
## Munky's room server. Headsets connect to it with a room code, and it passes messages
## between everyone in the same room. It never stores or prints messages, voices or codes.
##
## Start it with:  godot --headless --path munkyserver --script res://server.gd -- --port=47900
## Options: --port, --bind, and for testing slow internet: --lag, --jitter, --stall
## (milliseconds, and how many messages in 100 get stuck for a moment).

## Messages. RelayPeer in the game uses the same numbers.
enum Msg { NONE, HELLO, DATA, ANSWER, KICK, WELCOME, JOIN, LEAVE, KNOCK, KNOCK_GONE, WAIT, REFUSED, PING }

const MAX_CLIENTS := 200
const MAX_ROOM := 10
const MAX_WAITING := 5
const MAX_MESSAGE := 32768
const HELLO_TIME := 6.0
const SILENCE_TIME := 20.0
const WAIT_TIME := 180.0
## The game hangs up by itself after hearing why. This gives the message time to arrive.
const GOODBYE_TIME := 2.0
## An empty room is remembered this long, so friends can come back after the host leaves.
const REMEMBER_TIME := 120.0
## More than this in a second isn't a normal player.
const MAX_BYTES := 600000
const MAX_MESSAGES := 1500
## When a slow connection has this much waiting, movement is skipped instead of piling up.
const CROWDED := 24000
const OUT_BUFFER := 262144
const FIRST_ID := 1000000
const STALL_MS := 250
## The same list as in the game.
const EASY_CODES: Array[String] = ["6969", "1337", "2580", "0852", "1122", "6767", "QWER", "ASDF",
	"ZXCV", "QWERTY", "ASDFGH", "MUNKY", "MONKEY", "GORILLA", "TEST", "GAME", "POOP", "COOL", "HELLO", "ROBLOX"]


class Client:
	var socket := WebSocketPeer.new()
	var room: Room
	var id := 0
	## Secret, and never shown to anyone.
	var key := ""
	## What others see instead: it stays the same, but can't be turned back into the key.
	var face := ""
	var age := 0.0
	var silence := 0.0
	var bytes := 0
	var messages := 0
	var waiting := false
	var closing := false
	var goodbye := 0.0
	## Only used when pretending to be slow internet: [when, message].
	var late: Array = []


class Room:
	var name := ""
	var members := {}
	var waiting := {}
	var allowed := {}
	var banned := {}
	var refusals := {}
	var empty_time := 0.0


var _listener := TCPServer.new()
var _clients: Array[Client] = []
var _rooms := {}
var _second := 0.0
var _lag := 0
var _jitter := 0
var _stall := 0
## Tests use this so a forgotten server closes itself. 0 means never.
var _idle_limit := 0.0
var _idle := 0.0


func _initialize() -> void:
	Engine.max_fps = 200
	var port := 47900
	if OS.get_environment("PORT").is_valid_int():
		port = OS.get_environment("PORT").to_int()
	var bind := "*"
	for argument in OS.get_cmdline_user_args():
		var value := argument.get_slice("=", 1)
		match argument.get_slice("=", 0):
			"--port":
				port = value.to_int()
			"--bind":
				bind = value
			"--lag":
				_lag = value.to_int()
			"--jitter":
				_jitter = value.to_int()
			"--stall":
				_stall = value.to_int()
			"--idle":
				_idle_limit = value.to_float()
	if _listener.listen(port, bind) != OK:
		printerr("Port %d is busy." % port)
		quit(1)
		return
	print("Munky server ready on port %d" % port)


func _process(delta: float) -> bool:
	while _listener.is_connection_available():
		_accept(_listener.take_connection())
	_second += delta
	var new_second := _second >= 1.0
	if new_second:
		_second = 0.0
	for client: Client in _clients.duplicate():
		_run(client, delta)
		if new_second:
			client.bytes = 0
			client.messages = 0
	for room: Room in _rooms.values():
		if room.members.is_empty():
			room.empty_time += delta
			if room.empty_time > REMEMBER_TIME:
				_rooms.erase(room.name)
	_idle = _idle + delta if _clients.is_empty() else 0.0
	return _idle_limit > 0.0 and _idle > _idle_limit


func _accept(stream: StreamPeerTCP) -> void:
	if _clients.size() >= MAX_CLIENTS:
		stream.disconnect_from_host()
		return
	stream.set_no_delay(true)
	var client := Client.new()
	client.socket.inbound_buffer_size = MAX_MESSAGE * 2
	client.socket.outbound_buffer_size = OUT_BUFFER
	if client.socket.accept_stream(stream) == OK:
		_clients.append(client)


func _run(client: Client, delta: float) -> void:
	if client not in _clients:
		return  # Left while someone earlier in the list was being handled.
	client.age += delta
	client.silence += delta
	_send_late(client)
	client.socket.poll()
	match client.socket.get_ready_state():
		WebSocketPeer.STATE_CLOSED:
			_clients.erase(client)
			_leave(client)
			return
		WebSocketPeer.STATE_OPEN:
			while not client.closing and client.socket.get_available_packet_count() > 0:
				_read(client, client.socket.get_packet())
			if client.closing and client.late.is_empty():
				client.goodbye += delta
				if client.goodbye > GOODBYE_TIME:
					client.socket.close(1000)
	var too_slow := client.key.is_empty() and client.age > HELLO_TIME
	if client.waiting and client.age > WAIT_TIME:
		_refuse(client, "nobody_answered")
	elif too_slow or client.silence > SILENCE_TIME:
		_drop(client)


## Closes a connection without waiting for it to agree.
func _drop(client: Client) -> void:
	client.socket.close(-1)
	_clients.erase(client)
	_leave(client)


func _read(client: Client, message: PackedByteArray) -> void:
	client.silence = 0.0
	client.bytes += message.size()
	client.messages += 1
	if message.is_empty() or message.size() > MAX_MESSAGE or client.bytes > MAX_BYTES \
			or client.messages > MAX_MESSAGES:
		client.closing = true
		_leave(client)
		return
	if client.key.is_empty():
		if message[0] == Msg.HELLO:
			_hello(client, message.slice(1))
		else:
			client.closing = true
		return
	if client.room == null or client.waiting:
		return
	match message[0]:
		Msg.DATA:
			if message.size() > 6:
				_pass_on(client, message)
		Msg.ANSWER:
			if client.id == 1 and message.size() == 6:
				_answer(client.room, message.decode_s32(1), message[5] == 1)
		Msg.KICK:
			if client.id == 1 and message.size() == 5:
				_kick(client.room, message.decode_s32(1))


# --- Rooms ------------------------------------------------------------------

func _hello(client: Client, data: PackedByteArray) -> void:
	var words := data.get_string_from_ascii().split("|") if data.size() <= 64 else PackedStringArray()
	if words.size() != 3 or words[0].is_empty() or not _is_code(words[1]) or not _is_key(words[2]):
		client.closing = true
		return
	client.key = words[2]
	client.face = ("munky-face|" + client.key).sha256_text().left(16)
	if is_easy(words[1]):
		_refuse(client, "easy_code")
		return
	# Different versions of the game never meet.
	var room_name := words[0] + "|" + words[1]
	var room: Room = _rooms.get(room_name)
	if room and room.banned.has(client.key):
		_refuse(client, "kicked")
		return
	if room == null or (room.members.is_empty() and not room.allowed.has(client.key)):
		room = Room.new()
		room.name = room_name
		_rooms[room_name] = room
	for old: Client in room.members.values() + room.waiting.values():
		if old.key == client.key:  # The same headset came back before its old connection ended.
			_drop(old)
	if room.members.is_empty():
		_admit(client, room, 1)
	elif room.members.size() >= MAX_ROOM:
		_refuse(client, "full")
	elif room.allowed.has(client.key):
		_admit(client, room, _new_id(room))
	elif room.waiting.size() >= MAX_WAITING:
		_refuse(client, "busy")
	else:
		client.room = room
		client.waiting = true
		client.age = 0.0
		client.id = _new_id(room)
		room.waiting[client.id] = client
		_send(client, PackedByteArray([Msg.WAIT]))
		_send(room.members[1], _about(Msg.KNOCK, client.id, client.face))


func _admit(client: Client, room: Room, id: int) -> void:
	client.room = room
	client.id = id
	client.waiting = false
	room.empty_time = 0.0
	room.allowed[client.key] = true
	var welcome := _about(Msg.WELCOME, id, client.face)
	for other: Client in room.members.values():
		welcome.append_array(_about(Msg.JOIN, other.id, other.face))
		_send(other, _about(Msg.JOIN, id, client.face))
	room.members[id] = client
	_send(client, welcome)


func _answer(room: Room, id: int, yes: bool) -> void:
	var client: Client = room.waiting.get(id)
	if client == null:
		return
	room.waiting.erase(id)
	if yes and room.members.size() < MAX_ROOM:
		_admit(client, room, id)
		return
	if not yes:
		room.refusals[client.key] = room.refusals.get(client.key, 0) + 1
		if room.refusals[client.key] >= 2:
			room.banned[client.key] = true
	client.room = null
	_refuse(client, "said_no" if not yes else "full")


func _kick(room: Room, id: int) -> void:
	var client: Client = room.members.get(id)
	if client == null or id == 1:
		return
	room.banned[client.key] = true
	room.allowed.erase(client.key)
	_leave(client)
	_refuse(client, "kicked")


func _refuse(client: Client, why: String) -> void:
	_leave(client)
	var message := PackedByteArray([Msg.REFUSED])
	message.append_array(why.to_ascii_buffer())
	_send(client, message)
	client.closing = true


## Takes someone out of their room. When the host goes, everyone looks for the room again,
## and the first one back becomes the new host.
func _leave(client: Client) -> void:
	var room := client.room
	client.room = null
	if room == null:
		return
	if client.waiting:
		client.waiting = false
		room.waiting.erase(client.id)
		if room.members.has(1):
			_send(room.members[1], _number(Msg.KNOCK_GONE, client.id))
		return
	room.members.erase(client.id)
	if client.id == 1:
		var others := room.members.values() + room.waiting.values()
		room.members.clear()
		room.waiting.clear()
		for other: Client in others:
			other.room = null
			other.waiting = false
			_refuse(other, "host_left")
	else:
		for other: Client in room.members.values():
			_send(other, _number(Msg.LEAVE, client.id))


func _new_id(room: Room) -> int:
	var id := randi_range(FIRST_ID, 0x7FFFFFFF)
	while room.members.has(id) or room.waiting.has(id):
		id = randi_range(FIRST_ID, 0x7FFFFFFF)
	return id


func _is_code(code: String) -> bool:
	return code.length() >= 4 and code.length() <= 6 \
		and _only_has(code, "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")


func _is_key(key: String) -> bool:
	return key.length() == 32 and _only_has(key, "0123456789abcdef")


func _only_has(text: String, letters: String) -> bool:
	for letter in text:
		if letter not in letters:
			return false
	return true


## Codes strangers would pick too: 1111, 1234, DCBA, 1212, and a few famous ones.
static func is_easy(code: String) -> bool:
	if code in EASY_CODES or (code.length() == 4 and code.left(2) == code.right(2)):
		return true
	var step := code.unicode_at(1) - code.unicode_at(0)
	for i in range(1, code.length()):
		if code.unicode_at(i) - code.unicode_at(i - 1) != step:
			return false
	return absi(step) < 2


# --- Messages ---------------------------------------------------------------

## [DATA, who it's for, how, the message]. It leaves with who it's from instead.
## 0 is for everyone, and a negative number is for everyone except that player.
func _pass_on(client: Client, message: PackedByteArray) -> void:
	var target := message.decode_s32(1)
	# Movement and voice are only useful right away. The lowest bits say how it was sent.
	var can_skip := message[5] & 3 != MultiplayerPeer.TRANSFER_MODE_RELIABLE
	message.encode_s32(1, client.id)
	if target > 0:
		var other: Client = client.room.members.get(target)
		if other and other != client:
			_send(other, message, can_skip)
		return
	for other: Client in client.room.members.values():
		if other != client and other.id != -target:
			_send(other, message, can_skip)


func _number(kind: Msg, id: int) -> PackedByteArray:
	var message := PackedByteArray()
	message.resize(5)
	message[0] = kind
	message.encode_s32(1, id)
	return message


## Someone's number and face: 21 bytes.
func _about(kind: Msg, id: int, face: String) -> PackedByteArray:
	var message := _number(kind, id)
	message.append_array(face.to_ascii_buffer())
	return message


func _send(client: Client, message: PackedByteArray, can_skip := false) -> void:
	if client.closing or client.socket.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return
	if can_skip and client.socket.get_current_outbound_buffered_amount() > CROWDED:
		return
	if _lag > 0:
		var due := Time.get_ticks_msec() + _lag + randi_range(0, _jitter)
		if randi() % 100 < _stall:
			due += STALL_MS
		if not client.late.is_empty():
			due = maxi(due, client.late.back()[0])  # Order never changes, just like the real thing.
		client.late.append([due, message])
	elif client.socket.send(message) != OK:
		client.closing = true


func _send_late(client: Client) -> void:
	while not client.late.is_empty() and client.late[0][0] <= Time.get_ticks_msec():
		client.socket.send(client.late.pop_front()[1])
