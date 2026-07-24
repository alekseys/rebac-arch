$ErrorActionPreference = 'Continue'
$key = azd env get-value MCP_API_KEY
$ep = "https://ca-mcp-jena-6qekrgfjylgby.blueriver-d00c703d.eastus2.azurecontainerapps.io/mcp"
$H = @("-H", "Authorization: Bearer $key", "-H", "Content-Type: application/json", "-H", "Accept: application/json, text/event-stream")
$hdr = New-TemporaryFile
$sw = [System.Diagnostics.Stopwatch]::StartNew()
curl.exe -s --max-time 15 -D $hdr.FullName -o $null -X POST $ep @H -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}'
"init_exit=$LASTEXITCODE elapsed=$($sw.ElapsedMilliseconds)ms"
$sid = (Select-String -Path $hdr.FullName -Pattern 'mcp-session-id:\s*(.+)').Matches.Groups[1].Value
if ($sid) { $sid = $sid.Trim() }
Remove-Item $hdr -Force
"sid=$sid"
curl.exe -s --max-time 10 -o $null -X POST $ep @H -H "mcp-session-id: $sid" -d '{"jsonrpc":"2.0","method":"notifications/initialized"}'
$sw.Restart()
$call = curl.exe -s --max-time 20 -X POST $ep @H -H "mcp-session-id: $sid" -d '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_graphs","arguments":{"dataset":"ds"}}}'
"call_exit=$LASTEXITCODE elapsed=$($sw.ElapsedMilliseconds)ms"
"call_body=$call"
