using System.Buffers.Binary;
using System.Diagnostics;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace LogcatMini.Core;

public sealed record ReplayRequest(string Name="",string Method="GET",string Url="",string Headers="",string Body="")
{
    public static readonly string[] Methods=["GET","POST","PUT","PATCH","DELETE","HEAD","OPTIONS"];
    public bool SendsBody=>Method is not ("GET" or "HEAD");
    public override string ToString()=>string.IsNullOrWhiteSpace(Name)?Method+" "+Url:Name;
    public HttpRequestMessage Prepare()
    {
        if(!Methods.Contains(Method)||!Uri.TryCreate(Url.Trim(),UriKind.Absolute,out var uri)||uri.Scheme is not ("http" or "https")||
           uri.Host.Length==0||uri.UserInfo.Length>0||uri.Fragment.Length>0)throw new ArgumentException("请填写完整 HTTP(S) 地址，不能包含账号、密码或 # 片段。");
        if(SendsBody&&(Body.Length==0||Encoding.UTF8.GetByteCount(Body)>4*1024*1024))throw new ArgumentException("此方法需要非空 Body，最大 4 MiB。");
        var request=new HttpRequestMessage(new HttpMethod(Method),uri);
        if(SendsBody)request.Content=new ByteArrayContent(Encoding.UTF8.GetBytes(Body));
        var names=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach(string line in Headers.Replace("\r\n","\n").Split('\n',StringSplitOptions.RemoveEmptyEntries))
        {
            var parts=line.Split(':',2,StringSplitOptions.TrimEntries);
            if(parts.Length!=2||parts[0].Length==0||parts[1].Any(c=>char.IsControl(c)&&c!='\t'))throw new ArgumentException("请求头格式应为 Header: value。");
            string name=parts[0];
            if(name.ToLowerInvariant() is "host" or "content-length" or "connection" or "transfer-encoding" or "accept-encoding")continue;
            if(!names.Add(name))throw new ArgumentException("请求头重复 · "+name);
            if(name.StartsWith("Content-",StringComparison.OrdinalIgnoreCase)){request.Content?.Headers.Add(name,parts[1]);continue;}
            request.Headers.Add(name,parts[1]);
        }
        return request;
    }
    static readonly HttpClient Http=new(new HttpClientHandler{UseCookies=false,AllowAutoRedirect=false,AutomaticDecompression=DecompressionMethods.All});
    public async Task<ReplayResult> Send(CancellationToken token)
    {
        using var request=Prepare();
        var timer=Stopwatch.StartNew();
        using var timeout=CancellationTokenSource.CreateLinkedTokenSource(token);timeout.CancelAfter(30000);
        using var response=await Http.SendAsync(request,HttpCompletionOption.ResponseHeadersRead,timeout.Token);
        using var stream=await response.Content.ReadAsStreamAsync(timeout.Token);
        const int max=2*1024*1024;byte[] bytes=new byte[max+1];int length=0;
        while(length<bytes.Length)
        {
            int n=await stream.ReadAsync(bytes.AsMemory(length),timeout.Token);if(n==0)break;length+=n;
        }
        var headers=string.Join("\n",response.Headers.Concat(response.Content.Headers).Select(h=>h.Key+": "+string.Join(", ",h.Value)));
        return new(this,DateTime.Now,(int)response.StatusCode,headers,Encoding.UTF8.GetString(bytes,0,Math.Min(length,max)),timer.ElapsedMilliseconds,length>max);
    }
    public string ReadS(int location)
    {
        if(location==0)
        {
            using var doc=JsonDocument.Parse(Body);
            var matches=doc.RootElement.EnumerateObject().Where(p=>p.Name=="s").ToArray();
            if(matches.Length==1&&matches[0].Value.ValueKind==JsonValueKind.String)return matches[0].Value.GetString()!;
        }
        else
        {
            var pairs=Fields(location).Where(pair=>Uri.UnescapeDataString(pair.Split('=',2)[0])=="s").ToArray();
            if(pairs.Length==1)
            {
                var value=pairs[0].Split('=',2).ElementAtOrDefault(1)??"";
                return Uri.UnescapeDataString(location==1?value.Replace('+',' '):value);
            }
        }
        throw new InvalidDataException("需要唯一的字符串 s 参数。");
    }
    List<string> Fields(int location)
    {
        var source=location==1?Body:Url.Split('?',2).ElementAtOrDefault(1)??"";
        return source.Length==0?[]:source.Split('&').ToList();
    }
    public ReplayRequest WriteS(string value,int location)
    {
        if(location==0)
        {
            using var doc=JsonDocument.Parse(Body);
            using var data=new MemoryStream();
            using(var writer=new Utf8JsonWriter(data))
            {
                writer.WriteStartObject();bool found=false;
                foreach(var property in doc.RootElement.EnumerateObject())
                {
                    if(property.Name!="s")property.WriteTo(writer);
                    else if(found)throw new InvalidDataException("存在多个 s 参数。");
                    else{writer.WriteString("s",value);found=true;}
                }
                if(!found)writer.WriteString("s",value);writer.WriteEndObject();
            }
            return this with {Body=Encoding.UTF8.GetString(data.ToArray())};
        }
        var fields=Fields(location);int index=-1;
        for(int i=0;i<fields.Count;i++)if(Uri.UnescapeDataString(fields[i].Split('=',2)[0])=="s")
        {if(index>=0)throw new InvalidDataException("存在多个 s 参数。");index=i;}
        string encoded="s="+Uri.EscapeDataString(value);
        if(index<0)fields.Add(encoded);else fields[index]=encoded;
        var text=string.Join('&',fields);return location==1?this with {Body=text}:this with {Url=Url.Split('?',2)[0]+"?"+text};
    }
    static Regex Pattern(string text)=>new(text,RegexOptions.IgnoreCase,TimeSpan.FromMilliseconds(100));
    static readonly Regex Start=Pattern("""\b(GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)\s+(?:request\s+[^,\r\n]+,\s*|(?:buffer\s+)?url\s*->\s*)?(https?://[^\s<>"']+?)(?=\s*,\s*params\s*:|\s|$)""");
    public static ReplayRequest Import(LogRecord row,IReadOnlyList<LogRecord> logs)
    {
        int position=0;while(position<logs.Count&&logs[position].Id!=row.Id)position++;
        // Reunite the physical lines of one logger call before choosing a trace. Do not take an
        // adjacent request's JSON, even when both requests use the same network worker.
        var logical=new List<LogRecord>();
        var label=Pattern(@"^request\s*(?:body|headers|params)\b");
        var boundary=Pattern(@"^(?:request|response)\s*(?:body|headers|params)\b|^-->|^<--");
        foreach(var part in logs.Skip(Math.Max(0,position-600)).Take(Math.Min(600,position)+601))
        {
            if(part.Pid!=row.Pid||part.Tag!=row.Tag||part.Date!=row.Date)continue;
            var prev=logical.LastOrDefault();
            if(prev!=null&&prev.Tid==part.Tid&&prev.Time==part.Time&&prev.Id+1==part.Id&&
               label.IsMatch(prev.DisplayMessage)&&!prev.Message.Contains('\n')&&part.Message==part.DisplayMessage&&
               !boundary.IsMatch(part.Message)&&LogAnalysis.Trace(part)==null&&part.Message.Length+prev.Message.Length<=2097152)
            {
                var combined=prev with {Message=prev.Message+"\n"+part.Message};
                logical[^1]=combined;
                if(part.Id==row.Id||prev.Id==row.Id)row=combined;
            }
            else logical.Add(part);
        }
        var trace=LogAnalysis.Trace(row);
        var block=logical.Where(r=>trace!=null?LogAnalysis.Trace(r)==trace:r.Tid==row.Tid&&(r.Id==row.Id||
            (r.Id<row.Id?LogAnalysis.Interval(r,row):LogAnalysis.Interval(row,r))?.TotalSeconds<=10)).ToList();
        if(trace==null)
        {
            int i=block.FindIndex(r=>r.Id==row.Id);
            int start=i<0?-1:block.FindLastIndex(i,r=>Start.IsMatch(r.DisplayMessage));
            if(start>=0)
            {
                int end=block.FindIndex(start+1,r=>Start.IsMatch(r.DisplayMessage)||r.Message.Contains("<--"));
                block=end>=0&&i>end?[row]:block.GetRange(start,(end<0?block.Count:end)-start);
            }
            else block=[row];
        }
        if(block.Count==0)block=[row];
        if(block.Sum(r=>(long)Encoding.UTF8.GetByteCount(r.Message))>4*1024*1024)throw new IOException("导入片段过长。");
        var text=string.Join('\n',block.Select(r=>r.DisplayMessage));
        var startLine=Start.Match(text);
        var url=startLine.Success?startLine.Groups[2].Value:Pattern("""https?://[^\s<>"']+""").Match(row.Message).Value.TrimEnd(',',')','}',']');
        string method=startLine.Success?startLine.Groups[1].Value:Pattern("""\bmethod\s*[:=]\s*["']?(GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)""").Match(row.Message).Groups[1].Value;
        method=method.Length==0?"GET":method.ToUpperInvariant();
        string Payload(string label)
        {
            var marker=Pattern(@"(?:^|\s)(?:"+label+@")(?=\s|[:=]|$)[ \t]*(?:\[(\d+)/(\d+)\])?");
            var pieces=new List<(int Index,int Total,string Text)>();
            foreach(var entry in block)
            {
                var message=entry.DisplayMessage;var match=marker.Match(message);if(!match.Success)continue;
                string tail=message[(match.Index+match.Length)..];
                int newline=tail.IndexOf('\n');
                string content=newline>=0?tail[(newline+1)..]:Pattern(@"^[ \t]*[:=][ \t]*(.*)").Match(tail).Groups[1].Value;
                if(match.Groups[1].Success)
                {
                    if(!int.TryParse(match.Groups[1].Value,out int index)||!int.TryParse(match.Groups[2].Value,out int total))return "";
                    pieces.Add((index,total,content));
                }
                else if(content.Length>0)return content.Trim();
            }
            for(int i=0;i<pieces.Count;i++)if(pieces[i].Index!=i+1||pieces[i].Total!=pieces.Count)return "";
            return string.Concat(pieces.Select(p=>p.Text));
        }
        string headers=Payload(@"request\s*headers"),body=Payload(@"request\s*body|post params");
        if(startLine.Success)
        {
            var tail=text[(startLine.Index+startLine.Length)..];
            var named=Pattern(@"^\s*,\s*params\s*:\s*([^\r\n]+)").Match(tail);
            if(named.Success&&method is not ("GET" or "HEAD"))body=named.Groups[1].Value;
            else if(body.Length==0&&headers.Length==0&&text.Contains("-->")&&!Pattern(@"request\s*(?:body|headers|params)|post params").IsMatch(text))
            {
                var h=new List<string>();var b=new List<string>();bool inBody=false;
                foreach(string line in tail.Split('\n').Skip(1))
                {
                    if(line.Contains("--> END")||line.Contains("<--"))break;
                    if(line.Length==0){if(h.Count>0)inBody=true;continue;}
                    if(line.StartsWith('{')||line.StartsWith('['))inBody=true;
                    if(inBody)b.Add(line);else if(Regex.IsMatch(line,@"^[\w-]+:\s"))h.Add(line);
                }
                body=string.Join('\n',b);headers=string.Join('\n',h);
            }
        }
        if(headers.StartsWith('{'))try{using var doc=JsonDocument.Parse(headers);headers=string.Join('\n',doc.RootElement.EnumerateObject().Select(p=>p.Name+": "+p.Value));}catch(JsonException){}
        if(body.Contains("run-as ")||body.Contains("<omitted")||body.Contains("<not retained")||body=="<empty>")body="";
        if(!headers.Contains("Content-Type:",StringComparison.OrdinalIgnoreCase)&&(body.StartsWith('{')||body.StartsWith('[')||body.StartsWith("s=")))
            headers=(headers+"\nContent-Type: "+(body.StartsWith("s=")?"application/x-www-form-urlencoded":"application/json; charset=utf-8")).Trim();
        return new("",method,url,headers,body);
    }
}
public sealed record ReplayResult(ReplayRequest Request,DateTime Time,int Status,string Headers,string Body,long Milliseconds,bool Truncated=false,string? Error=null)
{
    public override string ToString()=>$"{Time:MM-dd HH:mm:ss}  ·  {(Error==null?Status:"失败")}  ·  {Request}";
}
public sealed class ReplayHistory
{
    public List<ReplayRequest> Saved {get;set;}=[];
    public List<ReplayResult> Sent {get;set;}=[];
    static string FileName=>Path.Combine(Preferences.DirectoryPath,"request-history.json");
    public static ReplayHistory Load()
    {
        try{return JsonSerializer.Deserialize<ReplayHistory>(File.ReadAllText(FileName))??new();}
        catch(Exception e)when(e is IOException or UnauthorizedAccessException or JsonException){return new();}
    }
    public void Save()
    {
        if(Sent.Count>200)Sent.RemoveRange(200,Sent.Count-200);
        Directory.CreateDirectory(Preferences.DirectoryPath);
        using(var f=File.Create(FileName+".tmp"))JsonSerializer.Serialize(f,this);
        File.Move(FileName+".tmp",FileName,true);
    }
}

public static class ReplayPacket
{
    static readonly string? serviceUrl=Environment.GetEnvironmentVariable("LOGCAT_MINI_DECRYPT_URL");
    public static string Endpoint =>
        Uri.TryCreate(serviceUrl,UriKind.Absolute,out var url) && url.Scheme is "https" or "http" &&
        url.UserInfo.Length==0 && url.Fragment.Length==0
            ? url.AbsoluteUri : throw new IOException("请设置 LOGCAT_MINI_DECRYPT_URL 为获准使用的服务地址并重启应用。");
    public static string Encrypt(string text,RSA? supplied=null)
    {
        if(Encoding.UTF8.GetByteCount(text)>2097152)throw new InvalidDataException("明文超过 2 MiB。");
        if(supplied==null)throw new InvalidOperationException("请先导入与目标服务对应的 RSA 公钥 PEM。");
        byte[] key=Encoding.ASCII.GetBytes(RandomNumberGenerator.GetString("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ",16));
        using var aes=Aes.Create();aes.Key=key;
        var wrapped=supplied.Encrypt(key,RSAEncryptionPadding.Pkcs1);var payload=aes.EncryptCbc(Encoding.UTF8.GetBytes(text),key);
        var length=new byte[4];BinaryPrimitives.WriteInt32LittleEndian(length,wrapped.Length);
        return Convert.ToBase64String((byte[])[3,..length,..wrapped,..payload]);
    }
    public static string Decrypt(string encoded,RSA? rsa=null)
    {
        if(encoded.Length>4194304)throw new InvalidDataException("参数过长。");
        var data=Convert.FromBase64String(encoded);var utf8=new UTF8Encoding(false,true);
        if(data.Length>0&&data[0]==1)return utf8.GetString(data,1,data.Length-1);
        if(data.Length<6||data[0] is not (2 or 3))throw new InvalidDataException("不支持此 s 报文。");
        int n=BinaryPrimitives.ReadInt32LittleEndian(data.AsSpan(1));
        if(n is <1 or >16384||data.Length<=5+n||(data.Length-5-n)%16!=0)throw new InvalidDataException("报文长度无效。");
        var key=data[5..(5+n)];
        if(data[0]==3)key=rsa?.Decrypt(key,RSAEncryptionPadding.Pkcs1)??throw new InvalidOperationException("需要导入相应的 RSA 私钥，仅本次窗口有效。");
        if(key.Length!=16)throw new InvalidDataException("密钥长度无效。");
        using var aes=Aes.Create();aes.Key=key;
        return utf8.GetString(aes.DecryptCbc(data.AsSpan(5+n),key));
    }
    public static async Task<string> Service(string value,string mode,CancellationToken token)
    {
        var result=await new ReplayRequest("","POST",Endpoint,"Content-Type: application/json;charset=UTF-8",JsonSerializer.Serialize(new{is_new=mode,encrpt_params=value})).Send(token);
        if(result.Status!=200||result.Truncated)throw new IOException("服务未返回完整结果。");
        using var doc=JsonDocument.Parse(result.Body);
        if(doc.RootElement.GetProperty("result_code").GetInt32()!=200||!doc.RootElement.TryGetProperty("data",out var data)||data.ValueKind==JsonValueKind.Null||
            data.ToString().Contains("no decrpt message",StringComparison.OrdinalIgnoreCase))throw new IOException("请核对 s 和 old / new 模式。");
        return data.ValueKind==JsonValueKind.String?data.GetString()!:data.GetRawText();
    }
}
