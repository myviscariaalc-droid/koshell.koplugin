-- LuaSec builds bundled with older readers verify neither the chain nor the
-- hostname by default. Check both before LuaSocket sends any HTTP headers.
local TLS = {}

local function ca_bundle(configured)
  local paths = configured and configured ~= "" and { configured } or {
    "data/ca-bundle.crt", "/etc/ssl/certs/ca-certificates.crt", "/etc/ssl/cert.pem",
    "/etc/pki/tls/certs/ca-bundle.crt",
  }
  for _, path in ipairs(paths) do
    local file = io.open(path, "rb")
    if file then file:close(); return path end
  end
end

local function ip_bytes(text)
  local ffi = require("ffi")
  pcall(ffi.cdef, "int inet_pton(int, const char *, void *);")
  local ipv6 = text:find(":", 1, true)
  local buffer = ffi.new("uint8_t[16]")
  local family = ipv6 and (ffi.os == "OSX" and 30 or 10) or 2
  if ffi.C.inet_pton(family, text, buffer) == 1 then return ffi.string(buffer, ipv6 and 16 or 4) end
end

function TLS.matches(cert, host)
  host = host:lower():gsub("%.$", "")
  local names = (cert:extensions() or {})["2.5.29.17"] or {}
  local ip = ip_bytes(host)
  if ip then
    for _, name in ipairs(names.iPAddress or {}) do
      if ip_bytes(name) == ip then return true end
    end
  else
    for _, name in ipairs(names.dNSName or {}) do
      name = name:lower()
      if name == host then return true end
      local suffix = name:match("^%*%.([%w.-]+)$")
      if suffix and suffix:find(".", 1, true) and host:match("^[^.]+%.(.+)$") == suffix then return true end
    end
  end
  return false
end

function TLS.parse_proxy(address)
  local url = require("socket.url")
  local proxy = url.parse(address) or {}
  if proxy.scheme ~= "http" or not proxy.host then return nil, "expected an HTTP proxy address" end
  proxy.port = tonumber(proxy.port or 3128)
  if not proxy.port or proxy.port < 1 or proxy.port > 65535 then return nil, "invalid proxy port" end
  return proxy
end

local function tunnel(tcp, proxy, host, port, auth)
  if not auth and proxy.user then
    local unescape = require("socket.url").unescape
    auth = "Basic " .. require("mime").b64(unescape(proxy.user) .. ":" .. unescape(proxy.password or ""))
  end
  if auth and auth:find("%c") then return nil, "invalid proxy authorization" end
  local authority = (host:find(":", 1, true) and ("[" .. host .. "]") or host) .. ":" .. port
  local sent, err = tcp:send("CONNECT " .. authority .. " HTTP/1.1\r\nHost: " .. authority .. "\r\n"
    .. (auth and ("Proxy-Authorization: " .. auth .. "\r\n") or "") .. "\r\n")
  if not sent then return nil, err end
  local line, code = {}, nil
  for _ = 1, 16384 do
    local char, read_err = tcp:receive(1)
    if not char then return nil, read_err end
    if char == "\n" then
      local value = table.concat(line):gsub("\r$", "")
      if not code then
        code = tonumber(value:match("^HTTP/%d%.%d (%d%d%d)%f[%D]"))
        if not code or code < 200 or code >= 300 then return nil, "proxy refused HTTPS CONNECT" end
      elseif value == "" then
        return true
      end
      line = {}
    else
      line[#line + 1] = char
    end
  end
  return nil, "proxy response headers too large"
end

function TLS.transport(http, request, host, custom_ca, timeout)
  local trusted = ca_bundle(custom_ca)
  if not trusted then return nil, "the TLS certificate authority file could not be read" end
  local ssl_ok, ssl = pcall(require, "ssl")
  if not ssl_ok then return nil, "this KOReader build has no HTTPS support" end
  local proxy, auth
  if http.PROXY then
    local err
    proxy, err = TLS.parse_proxy(http.PROXY)
    if not proxy then return nil, err end
  end
  for name, value in pairs(request.headers) do
    if name:lower() == "proxy-authorization" then
      auth, request.headers[name] = value, nil
    end
  end
  request.create = function()
    local tcp = assert(require("socket").tcp())
    local connection = { socket = tcp }
    setmetatable(connection, { __index = function(self, key)
      return function(_, ...) return self.socket[key](self.socket, ...) end
    end })
    function connection:connect(address, port)
      local function fail(reason)
        self.socket:close()
        return nil, reason
      end
      self.socket:settimeout(timeout)
      local connected, err = self.socket:connect(proxy and proxy.host or address, proxy and proxy.port or port)
      if not connected then return fail(err) end
      if proxy then
        connected, err = tunnel(self.socket, proxy, host, port, auth)
        if not connected then return fail(err) end
      end
      local secure, wrap_error = ssl.wrap(self.socket, { mode = "client", protocol = "any",
        options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" }, verify = "peer", cafile = trusted })
      if not secure then return fail(wrap_error) end
      self.socket = secure
      secure:settimeout(timeout)
      if not ip_bytes(host) then secure:sni(host) end
      local handshook, reason = secure:dohandshake()
      if not handshook then return fail(reason) end
      local cert = secure:getpeercertificate()
      if not cert or not TLS.matches(cert, host) then return fail("certificate does not match " .. host) end
      return 1
    end
    return connection
  end
  if not proxy then return http.request end
  -- Older LuaSocket versions route to the proxy and add its credentials to the
  -- origin headers. Our socket owns CONNECT. Restore the global after this
  -- blocking call, including exceptions raised by LuaSocket.
  return function(options)
    local previous = http.PROXY
    http.PROXY = nil
    local ok, body, status, headers, line = pcall(http.request, options)
    http.PROXY = previous
    if not ok then error(body, 0) end
    return body, status, headers, line
  end
end

return TLS
