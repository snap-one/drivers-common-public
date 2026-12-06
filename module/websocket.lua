-- Copyright 2026 Snap One, LLC. All rights reserved.

COMMON_WEBSOCKET_VER = 20

require ('drivers-common-public.global.handlers')
require ('drivers-common-public.global.timer')

Metrics = require ('drivers-common-public.module.metrics')

local wsObject = {}

do -- define globals
	DEBUG_WEBSOCKET = DEBUG_WEBSOCKET or false
end

function wsObject:new (url, additionalHeaders, wssOptions, keepAliveOptions)
	if (type (additionalHeaders) ~= 'table') then
		additionalHeaders = nil
	end

	if (self.Sockets and self.Sockets [url]) then
		local ws = self.Sockets [url]
		ws.additionalHeaders = additionalHeaders
		return ws
	end

	-- important values to be incorporated into our WebSocket object
	local protocol, host, port, resource

	-- temporary values for parsing
	local rest, hostport

	protocol, rest = string.match (url or '', '(wss?)://(.*)')

	hostport, resource = string.match (rest or '', '(.-)(/.*)')
	if (not (hostport and resource)) then
		hostport = rest
		resource = '/'
	end

	host, port = string.match (hostport or '', '(.-):(.*)')

	if (not (host and port)) then
		host = hostport
		if (protocol == 'ws') then
			port = 80
		elseif (protocol == 'wss') then
			port = 443
		end
	end

	port = tonumber (port)

	if (type (wssOptions) ~= 'table') then
		wssOptions = {}
	end

	if (type (keepAliveOptions) ~= 'table') then
		keepAliveOptions = {}
	end

	if (type (keepAliveOptions.sendPings) ~= 'boolean') then
		keepAliveOptions.sendPings = true
	end

	if (type (keepAliveOptions.pingInterval) ~= 'number') then
		keepAliveOptions.pingInterval = 30
	elseif (keepAliveOptions.pingInterval < 15) then
		keepAliveOptions.pingInterval = 15
	end

	if (type (keepAliveOptions.pongResponseTimeout) ~= 'number') then
		keepAliveOptions.pongResponseTimeout = 10
	elseif (keepAliveOptions.pongResponseTimeout < 5) then
		keepAliveOptions.pongResponseTimeout = 5
	end

	if (keepAliveOptions.pongResponseTimeout >= keepAliveOptions.pingInterval) then
		keepAliveOptions.pongResponseTimeout = keepAliveOptions.pingInterval - 1
	end

	if (type (keepAliveOptions.missedPongsTrigger) ~= 'number') then
		keepAliveOptions.missedPongsTrigger = 1
	elseif (keepAliveOptions.missedPongsTrigger < 1) then
		keepAliveOptions.missedPongsTrigger = 1
	end

	if (protocol and host and port and resource) then
		local ws = {
			url = url,
			protocol = protocol,
			host = host,
			port = port,
			resource = resource,
			buf = '',
			additionalHeaders = additionalHeaders or {},
			wssOptions = wssOptions,
			sendPings = keepAliveOptions.sendPings,
			pingInterval = keepAliveOptions.pingInterval,
			pongResponseTimeout = keepAliveOptions.pongResponseTimeout,
			missedPongsTrigger = keepAliveOptions.missedPongsTrigger,
			missedPongs = 0,
		}

		ws.timerPrefix = 'WS_' .. url .. '_Timer_'

		setmetatable (ws, self)
		self.__index = self

		ws.metrics = Metrics:new ('dcp_websocket', COMMON_WEBSOCKET_VER)

		self.Sockets = self.Sockets or {}
		self.Sockets [url] = ws

		ws.metrics:SetCounter ('Init')
		ws:setupC4Connection ()

		return ws
	else
		self.metrics:SetCounter ('Error_Init')
		return nil, 'invalid WebSocket URL provided:' .. (url or '')
	end
end

function wsObject:delete (onComplete)
	if (type (onComplete) ~= 'function') then
		onComplete = nil
	end

	-- a second delete runs its callback after the earlier one and does not push back the close
	if (self.deleteAfterClosing) then
		if (onComplete) then
			local earlier = self.onDeleteComplete
			self.onDeleteComplete = function ()
				if (earlier) then
					earlier ()
				end
				onComplete ()
			end
		end
		return nil
	end

	self.deleteAfterClosing = true
	self.onDeleteComplete = onComplete
	self:Close ()

	self.metrics:SetCounter ('Delete')
	return nil
end

function wsObject:Start ()
	print ('Starting Web Socket... Opening net connection to ' .. self.url)

	if (self.netBinding and self.protocol and self.port) then
		self.metrics:SetCounter ('Start')
		C4:NetDisconnect (self.netBinding, self.port)
		C4:NetConnect (self.netBinding, self.port)
	else
		self.metrics:SetCounter ('Error_Start')
		print ('C4 network connection not setup')
	end

	return self
end

function wsObject:Close ()
	self.running = false
	if (self.connected) then
		local pkt = string.char (0x88, 0x82, 0x00, 0x00, 0x00, 0x00, 0x03, 0xE8)
		if (DEBUG_WEBSOCKET) then
			print ('TX CLOSE REQUEST')
		end
		self:sendToNetwork (pkt)
	end

	local _timer = function (timer)
		if (self.netBinding) then
			C4:NetDisconnect (self.netBinding, self.port)
		end
		if (self.deleteAfterClosing) then
			self.deleteAfterClosing = nil

			if (self.Sockets) then
				if (self.url) then
					self.Sockets [self.url] = nil
				end
				if (self.netBinding) then
					OCS [self.netBinding] = nil
					RFN [self.netBinding] = nil
					self.Sockets [self.netBinding] = nil
				end
			end

			if (self.netBinding) then
				C4:SetBindingAddress (self.netBinding, '')
			end
		end

		local onComplete = self.onDeleteComplete
		self.onDeleteComplete = nil
		if (onComplete) then
			onComplete ()
		end
	end

	CancelTimer (self.timerPrefix .. 'Ping')
	CancelTimer (self.timerPrefix .. 'PongResponse')

	SetTimer (self.timerPrefix .. 'Closing', 3 * ONE_SECOND, _timer)

	return self
end

function wsObject:Send (s, opcode)
	-- 0x81 is a final text frame; pass 0x82 for a final binary frame
	opcode = opcode or 0x81
	if (self.connected) then
		local len = string.len (s)
		local lenstr
		if (len <= 125) then
			lenstr = string.char (opcode, bit.bor (len, 0x80))
		elseif (len <= 65535) then
			lenstr = string.char (opcode, bit.bor (126, 0x80)) .. tohex (string.format ('%04X', len))
		else
			lenstr = string.char (opcode, bit.bor (127, 0x80)) .. tohex (string.format ('%016X', len))
		end

		local mask = {
			math.random (0, 255),
			math.random (0, 255),
			math.random (0, 255),
			math.random (0, 255),
		}

		local pkt = {
			lenstr,
			string.char (mask [1]),
			string.char (mask [2]),
			string.char (mask [3]),
			string.char (mask [4]),
		}

		table.insert (pkt, self:Mask (s, mask))

		local pkt = table.concat (pkt)
		if (DEBUG_WEBSOCKET) then
			local d = { '', 'TX', }

			table.insert (d, '')
			table.insert (d, s)
			table.insert (d, '')

			local d = table.concat (d, '\r\n')

			print (d)
		end
		self:sendToNetwork (pkt)
	end

	return self
end

function wsObject:SetProcessMessageFunction (f)
	local _f = function (websocket, data)
		local success, ret = pcall (f, websocket, data)
		if (success == false) then
			self.metrics:SetCounter ('Error_ProcessMessageCallback')
			print ('Websocket callback ProcessMessage error: ', ret, data)
		end
	end
	self.ProcessMessage = _f

	return self
end

function wsObject:SetClosedByRemoteFunction (f)
	local _f = function (websocket)
		local success, ret = pcall (f, websocket)
		if (success == false) then
			self.metrics:SetCounter ('Error_ClosedByRemoteCallback')
			print ('Websocket callback ClosedByRemote error: ', ret)
		end
	end
	self.ClosedByRemote = _f

	return self
end

function wsObject:SetEstablishedFunction (f)
	local _f = function (websocket)
		local success, ret = pcall (f, websocket)
		if (success == false) then
			self.metrics:SetCounter ('Error_EstablishedCallback')
			print ('Websocket callback Established error: ', ret)
		end
	end
	self.Established = _f

	return self
end

function wsObject:SetOfflineFunction (f)
	local _f = function (websocket)
		local success, ret = pcall (f, websocket)
		if (success == false) then
			self.metrics:SetCounter ('Error_OfflineCallback')
			print ('Websocket callback Offline error: ', ret)
		end
	end
	self.Offline = _f

	return self
end

-- Functions below this line should not be called directly by users of this library

-- SetBindingAddress (binding, '') does not free a binding for good, since the controller keeps
-- resolving the host and fills the address back in, so the scan below never sees it as free
-- again. Each endpoint keeps the bindings it has taken and a new socket reuses one no live
-- socket owns, so reconnecting does not use up 6100 to 6199.
local EndpointBindings = {}

function wsObject:setupC4Connection ()
	local endpoint = tostring (self.protocol) .. '://' .. tostring (self.host) .. ':' .. tostring (self.port)
	local bindings = EndpointBindings [endpoint] or {}
	EndpointBindings [endpoint] = bindings

	for _, binding in ipairs (bindings) do
		local owner = self.Sockets and self.Sockets [binding]
		if (owner == nil or owner == self) then
			self.netBinding = binding
			break
		end
	end

	local i = 6100
	while (not self.netBinding and i < 6200) do
		local checkAddress = C4:GetBindingAddress (i)
		if (checkAddress == nil or checkAddress == '') then
			self.netBinding = i
			table.insert (bindings, i)
		end
		i = i + 1
	end

	if (self.netBinding and self.protocol) then
		self.Sockets = self.Sockets or {}
		self.Sockets [self.netBinding] = self

		if (self.protocol == 'wss') then
			C4:CreateNetworkConnection (self.netBinding, self.host, 'SSL')
			C4:NetPortOptions (self.netBinding, self.port, 'SSL', self.wssOptions)
		else
			C4:CreateNetworkConnection (self.netBinding, self.host)
		end

		OCS = OCS or {}
		OCS [self.netBinding] = function (idBinding, nPort, strStatus)
			self:ConnectionChanged (strStatus)
		end

		RFN = RFN or {}
		RFN [self.netBinding] = function (idBinding, nPort, strData)
			self:ParsePacket (strData)
		end
	else
		self.metrics:SetCounter ('Error_NoNetBinding')
	end
	return self
end

function wsObject:MakeHeaders ()
	self.key = ''
	for i = 1, 16 do
		self.key = self.key .. string.char (math.random (33, 125))
	end
	self.key = C4:Base64Encode (self.key)

	-- RFC 6455 4.1: Host carries the port only when it is not the default
	local hostHeader = self.host
	if (not ((self.protocol == 'ws' and self.port == 80) or (self.protocol == 'wss' and self.port == 443))) then
		hostHeader = self.host .. ':' .. self.port
	end

	local headers = {
		'GET ' .. self.resource .. ' HTTP/1.1',
		'Host: ' .. hostHeader,
		'Cache-Control: no-cache',
		'Pragma: no-cache',
		'Connection: Upgrade',
		'Upgrade: websocket',
		'Sec-WebSocket-Key: ' .. self.key,
		'Sec-WebSocket-Version: 13',
		'User-Agent: C4WebSocket/' .. COMMON_WEBSOCKET_VER,
	}

	for _, header in ipairs (self.additionalHeaders or {}) do
		table.insert (headers, header)
	end

	table.insert (headers, '\r\n')

	local headers = table.concat (headers, '\r\n')

	return headers
end

function wsObject:ParsePacket (strData)
	self.buf = (self.buf or '') .. strData

	if (self.running) then
		self:parseWSPacket ()
	else
		self:parseHTTPPacket ()
	end
end

function wsObject:parseWSPacket ()
	-- a read can end partway through a frame header; wait for the rest
	local buflen = string.len (self.buf)
	if (buflen < 2) then
		return
	end

	--diagnostic disables are because Driverworks embeds lpack which has different formats to Lua5.3 string.pack/unpack
	---@diagnostic disable-next-line: deprecated
	local _, h1, h2, b1, b2, b3, b4, b5, b6, b7, b8 = string.unpack (self.buf, 'bbbbbbbbbb')

	local final = (bit.band (h1, 0x80) == 0x80)
	local rsv1 = (bit.band (h1, 0x40) == 0x40)
	local rsv2 = (bit.band (h1, 0x20) == 0x20)
	local rsv3 = (bit.band (h1, 0x10) == 0x10)
	local opcode = bit.band (h1, 0x0F)

	---@diagnostic disable-next-line: param-type-mismatch
	local masked = (bit.band (h2, 0x80) == 0x80)
	local mask
	---@diagnostic disable-next-line: param-type-mismatch
	local len = bit.band (h2, 0x7F)

	local msglen = 0
	local headerlen = 2
	if (len <= 125) then
		-- 1-byte length
		msglen = len
	elseif (len == 126) then
		-- 2-byte length
		if (buflen < 4) then
			return
		end
		msglen = msglen + b1; msglen = msglen * 0x100
		msglen = msglen + b2;
		headerlen = 4
	elseif (len == 127) then
		-- 8-byte length
		if (buflen < 10) then
			return
		end
		msglen = msglen + b1; msglen = msglen * 0x100
		msglen = msglen + b2; msglen = msglen * 0x100
		msglen = msglen + b3; msglen = msglen * 0x100
		msglen = msglen + b4; msglen = msglen * 0x100
		msglen = msglen + b5; msglen = msglen * 0x100
		msglen = msglen + b6; msglen = msglen * 0x100
		msglen = msglen + b7; msglen = msglen * 0x100
		msglen = msglen + b8;
		headerlen = 10
	end

	if (masked) then
		local maskbytes = string.sub (self.buf, headerlen + 1, headerlen + 5)
		mask = {}
		for i = 1, 4 do
			mask [i] = string.byte (string.sub (maskbytes, i, i))
		end
		headerlen = headerlen + 4
	end

	if (string.len (self.buf) >= headerlen + msglen) then
		local thisFragment = string.sub (self.buf, headerlen + 1, headerlen + msglen)
		if (masked) then
			if (mask) then
				thisFragment = self:Mask (thisFragment, mask)
			else
				self.metrics:SetCounter ('Error_NoMaskReceived')
				print ('masked bit set but no mask received')
				self.buf = ''
				return
			end
		end
		self.buf = string.sub (self.buf, headerlen + msglen + 1)

		if (opcode == 0x08) then
			self.metrics:SetCounter ('ClosedByRemote')
			if (DEBUG_WEBSOCKET) then
				print ('RX CLOSE REQUEST')
			end
			if (self.ClosedByRemote) then
				self:ClosedByRemote ()
			end
		elseif (opcode == 0x09) then -- ping control frame
			if (DEBUG_WEBSOCKET) then
				print ('RX PING')
			end
			self:Pong (thisFragment)
		elseif (opcode == 0x0A) then -- pong control frame
			if (DEBUG_WEBSOCKET) then
				print ('RX PONG')
			end
			self.missedPongs = 0
			CancelTimer (self.timerPrefix .. 'PongResponse')
		elseif (opcode == 0x00) then -- continuation frame
			if (not self.fragment) then
				self.metrics:SetCounter ('Error_FramesOutOfOrder')
				print ('error: received continuation frame before start frame')
				self.buf = ''
				return
			end
			self.fragment = (self.fragment or '') .. thisFragment
		elseif (opcode == 0x01 or opcode == 0x02) then -- non-control frame, beginning of fragment
			self.fragment = thisFragment
		end

		if (final and opcode < 0x08) then
			local data = self.fragment
			self.fragment = nil

			if (DEBUG_WEBSOCKET) then
				local d = { '', 'RX', }

				table.insert (d, '')
				table.insert (d, data)
				table.insert (d, '')

				local d = table.concat (d, '\r\n')

				print (d)
			end

			if (self.ProcessMessage) then
				self:ProcessMessage (data)
			end
		end

		if (string.len (self.buf) > 0) then
			self:ParsePacket ('')
		end
	end
end

function wsObject:parseHTTPPacket ()
	local headers = {}
	for line in string.gmatch (self.buf, '(.-)\r\n') do
		local k, v = string.match (line, '%s*(.-)%s*[:/*]%s*(.+)')
		if (k and v) then
			k = string.upper (k)
			headers [k] = v
		end
	end

	local EOH = string.find (self.buf, '\r\n\r\n')

	if (EOH and headers ['SEC-WEBSOCKET-ACCEPT']) then
		self.buf = string.sub (self.buf, EOH + 4)
		local check = self.key .. '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'
		local hash = C4:Hash ('SHA1', check, { ['return_encoding'] = 'BASE64', })

		if (headers ['SEC-WEBSOCKET-ACCEPT'] == hash and
				string.lower (headers ['UPGRADE']) == 'websocket' and
				string.lower (headers ['CONNECTION']) == 'upgrade') then
			print ('WS ' .. self.url .. ' running')

			self.running = true
			self.metrics:SetCounter ('Running')
			if (self.Established) then
				self:Established ()
			end
		end
	end
end

function wsObject:Ping ()
	if (self.connected) then
		-- MASK of 0x00's
		local pkt = string.char (0x89, 0x80, 0x00, 0x00, 0x00, 0x00)
		if (DEBUG_WEBSOCKET) then
			print ('TX PING')
		end

		local _timer = function (timer)
			self.missedPongs = self.missedPongs + 1
			self.metrics:SetCounter ('MissingPong')
			if (self.missedPongs >= self.missedPongsTrigger) then
				print ('WS ' .. self.url .. ' appears disconnected - timed out waiting for PONG (' .. tostring (self.missedPongs) .. ' missed)')
				self.metrics:SetCounter ('MissingPongClosing')
				self:Close ()
			end
		end
		SetTimer (self.timerPrefix .. 'PongResponse', self.pongResponseTimeout * ONE_SECOND, _timer)

		self:sendToNetwork (pkt)
	end
end

function wsObject:Pong (data)
	if (self.connected) then
		-- RFC 6455 5.5.3: a pong carries the ping's application data
		data = string.sub (data or '', 1, 125)

		local mask = {
			math.random (0, 255),
			math.random (0, 255),
			math.random (0, 255),
			math.random (0, 255),
		}

		local pkt = {
			string.char (0x8A, bit.bor (string.len (data), 0x80)),
			string.char (mask [1], mask [2], mask [3], mask [4]),
			self:Mask (data, mask),
		}

		local pkt = table.concat (pkt)
		if (DEBUG_WEBSOCKET) then
			print ('TX PONG')
		end
		self:sendToNetwork (pkt)
	end
end

function wsObject:ConnectionChanged (strStatus)
	self.connected = (strStatus == 'ONLINE')

	CancelTimer (self.timerPrefix .. 'Ping')
	CancelTimer (self.timerPrefix .. 'PongResponse')

	self.missedPongs = 0
	self.buf = ''
	self.fragment = nil

	if (self.connected) then
		local pkt = self:MakeHeaders ()
		self:sendToNetwork (pkt)

		if (self.sendPings) then
			local _timer = function (timer)
				self:Ping ()
			end
			SetTimer (self.timerPrefix .. 'Ping', self.pingInterval * ONE_SECOND, _timer, true)
		end
		self.metrics:SetCounter ('Connected')
		print ('WS ' .. self.url .. ' connected')
	else
		if (self.running) then
			self.metrics:SetCounter ('DisconnectedWhileRunning')
			print ('WS ' .. self.url .. ' disconnected while running')
		else
			self.metrics:SetCounter ('DisconnectedWhileNotRunning')
			print ('WS ' .. self.url .. ' disconnected while not running')
		end
		self.running = false
		if (self.Offline) then
			self:Offline ()
		end
	end
end

function wsObject:sendToNetwork (packet)
	C4:SendToNetwork (self.netBinding, self.port, packet)
end

function wsObject:Mask (s, mask)
	if (type (mask) == 'table') then
	elseif (type (mask) == 'string' and string.len (mask) >= 4) then
		local m = {}
		for i = 1, string.len (mask) do
			table.insert (m, string.byte (mask [i]))
		end
		mask = m
	end

	local slen = string.len (s)
	local mlen = #mask

	local packet = {}

	for i = 1, slen do
		local pos = i % mlen
		if (pos == 0) then pos = mlen end
		local maskbyte = mask [pos]
		local sbyte = string.sub (s, i, i)
		local byte = string.byte (sbyte)
		local char = string.char (bit.bxor (byte, maskbyte))
		table.insert (packet, char)
	end

	local packet = table.concat (packet)
	return (packet)
end

return wsObject
