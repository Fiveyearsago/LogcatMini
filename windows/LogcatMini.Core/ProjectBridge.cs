using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace LogcatMini.Core;

public sealed record ProjectOption(string Id,string Title,string? Country=null)
{
    public override string ToString()=>Title;
}
public sealed record ProjectControl(string Id,string Title,string Value,ProjectOption[] Options);
public sealed record CheckRow(string Code,string Name,string Status,string Label,string Reward,string Balance,bool Report,bool Claim,string? FailedStage)
{
    public override string ToString()=>$"{Label}  ·  {Name}  [{Code}]  ·  奖励 {Reward}  余额 {Balance}  {FailedStage}";
}
public sealed record ProjectResults(bool Running,bool Restoring,bool BalanceError,bool HistoryError,bool InitializationFailed,
    string Before,string After,int Count,int Passed,int Failed,CheckRow[] Rows);
public sealed record ProjectWallet(string? Local,string? Cached,bool Inspected)
{
    public static string? Normalize(string text)
    {
        string t=text.Trim();
        if(!Regex.IsMatch(t,@"\A[0-9]{1,18}(\.[0-9]{1,8})?\z"))return null;
        var fields=t.Split('.');string whole=fields[0].TrimStart('0'),fraction=fields.Length==2?fields[1].TrimEnd('0'):"";
        return (whole.Length==0?"0":whole)+(fraction.Length==0?"":"."+fraction);
    }
}
public sealed record ProjectState(int Version,int Uid,string PackageID,string Product,string Host,string Revision,
    string VersionName,string Channel,string Account,string? AppName,string? Screen,string? TargetHost,bool Test,bool OnPage,bool Covered,
    ProjectControl[] Controls,string[] Allowed,ProjectResults? Check,bool StableReads=false,bool Occupied=false,string[]? Shortcuts=null,
    string? ToolScope=null,string? ToolID=null,string? ActiveTool=null,ProjectWallet? Wallet=null)
{
    public static readonly string[] Tools=["adjustPage","cloudConfig","cloudCommand","resetDialog"];
    public static ProjectState Parse(byte[] data,string package,int uid)
    {
        var s=JsonSerializer.Deserialize<ProjectState>(data,JsonSerializerOptions.Web);
        if(s is not {Version:1,Controls.Length:<=60,Allowed:not null}||s.Uid!=uid||s.PackageID!=package||!Guid.TryParseExact(s.Revision,"D",out _)||
           string.IsNullOrEmpty(s.Host)||string.IsNullOrEmpty(s.Product)||s.Wallet?.Local is {} balance&&ProjectWallet.Normalize(balance)!=balance||
           s.Controls.Any(c=>c==null||string.IsNullOrEmpty(c.Id)||string.IsNullOrEmpty(c.Title)||c.Options==null||c.Options.Length>300||
               c.Options.Any(o=>o==null||string.IsNullOrEmpty(o.Id))||c.Options.DistinctBy(o=>o.Id).Count()!=c.Options.Length||
               c.Options.Length==0&&c.Value is not ("on" or "off"))||s.Controls.DistinctBy(c=>c.Id).Count()!=s.Controls.Length||
           s.Check!=null&&(!s.OnPage||s.Check.Rows==null||s.Check.Rows.Length>256||s.Check.Rows.Any(r=>r==null||string.IsNullOrEmpty(r.Code))))
            throw new IOException("项目验证版本或应用身份不匹配，请刷新应用列表。");
        return s;
    }
    public bool Allows(string action,string value="")
    {
        if(Occupied||Covered&&action!="stop")return false;
        bool allowed=Allowed.Contains(action);
        if(action=="settingsPage")return !OnPage&&allowed&&value=="";
        if(action is "test" or "production")return !OnPage&&allowed&&value==""&&Test==(action=="production");
        if(action is "inspectBalance" or "setBalance" or "clearBalance")
            return !OnPage&&Wallet!=null&&allowed&&(action=="setBalance"?ProjectWallet.Normalize(value)==value:value=="");
        if(Tools.Contains(action))return !OnPage&&Guid.TryParseExact(ToolScope,"D",out _)&&Shortcuts?.Contains(action)==true&&allowed&&value=="";
        if(action=="scenario")return !OnPage&&allowed&&value!="auto"&&Allows("language",value);
        if(action=="open")return allowed&&!OnPage&&value=="";
        if(action is "start" or "retry" or "stop" or "exit")
            return allowed&&OnPage&&value==""&&Check is {Restoring:false} c&&(action=="stop")==c.Running&&(action!="retry"||c.Rows.Any(r=>r.Status=="FAILED"));
        if(OnPage||!Allowed.Contains("settings")||Controls.FirstOrDefault(c=>c.Id==action) is not {} control)return false;
        if(action=="buildType"&&value is not ("dev" or "alpha" or "release" or "debug" or "wtest"))return false;
        if(action is not ("ads" or "verbose" or "file" or "language" or "country" or "capture" or "buildType"))return false;
        return control.Options.Length==0?value is "on" or "off":control.Options.Any(o=>o.Id==value);
    }
}

/// One connection per request. The device issues the challenge and verifies the snapshot revision on writes.
public sealed class ProjectBridge
{
    readonly AdbClient adb;readonly string serial,package,user;readonly int uid;
    public ProjectBridge(AdbClient client,string serial,AndroidPackage app)
    {
        if(serial.Length==0||!AndroidPackage.ValidPackage(app.Id)||!Regex.IsMatch(app.Id,@"\A[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+\z")||
           !app.Uid.All(char.IsAsciiDigit)||!int.TryParse(app.Uid,out uid)||uid<=0)throw new ArgumentException("请选择已安装的 Debug 应用。");
        adb=client;this.serial=serial;package=app.Id;user=(uid/100000).ToString();
    }
    string[] RunAs=>user=="0"?["shell","run-as",package]:["shell","run-as",package,"--user",user];
    async Task<string> Run(string[] args,CancellationToken token)=>(await adb.Device(serial,args,token,8)).Trim();
    async Task VerifyUser(CancellationToken token)
    {
        if(await Run(["shell","am","get-current-user"],token)!=user)throw new IOException("手机用户已切换，请刷新应用列表。");
    }
    async Task CheckInstall(CancellationToken token)
    {
        await VerifyUser(token);
        string identity;
        try{identity=await Run([..RunAs,"id","-u"],token);}
        catch(IOException){throw new IOException("请安装并打开允许调试的 Debug 包。");}
        if(identity!=uid.ToString())throw new IOException("应用 UID 不匹配，请刷新应用列表并核对 Debug 包。");
        if(!(await Run(["shell","dumpsys","package",package],token)).Contains("["+package+".logcatmini.debug]"))
            throw new IOException("应用未接入项目验证，请安装包含验证服务的 Debug 包。");
    }
    public async Task Launch(CancellationToken token)
    {
        await CheckInstall(token);await PhoneTools.Launch(adb,serial,package,user,token);
    }
    public async Task<ProjectState> Read(CancellationToken token)=>ProjectState.Parse(await Send("read","","",token),package,uid);
    public async Task Perform(ProjectState state,string action,string value,CancellationToken token)
    {
        if(state.Uid!=uid||state.PackageID!=package||!state.Allows(action,value))throw new IOException("当前页面或应用不允许此操作。");
        if(ProjectState.Tools.Contains(action)&&state.Screen!="ProductSettingsActivity")
        {
            await Perform(state,"settingsPage","",token);
            await Task.Delay(750,token);
            var current=await Read(token);
            if(current.Screen!="ProductSettingsActivity"||current.Host!=state.Host||current.Test!=state.Test||current.Product!=state.Product||
               current.ToolScope!=state.ToolScope||!current.Allows(action))throw new IOException("手机页面或账号已变化，未打开工具。");
            state=current;
        }
        var data=await Send(action,value,state.Revision,token);
        using var doc=JsonDocument.Parse(data);
        if(!doc.RootElement.TryGetProperty("accepted",out var accepted)||accepted.ValueKind!=JsonValueKind.True)
            throw new IOException("未收到有效回执，请刷新核对。");
    }
    public static bool ValidEndpoint(string text)
    {
        var parts=text.Split(' ');
        return parts.Length==2&&parts[0].StartsWith("lcm_")&&parts[0].Length==40&&Guid.TryParseExact(parts[0][4..],"D",out _)&&
            parts[1].Length==72&&Guid.TryParseExact(parts[1][..36],"D",out _)&&Guid.TryParseExact(parts[1][36..],"D",out _);
    }
    async Task<byte[]> Send(string action,string value,string revision,CancellationToken token)
    {
        await VerifyUser(token);string info="";
        try{info=await Run([..RunAs,"head","-c","160","no_backup/logcatmini-v1"],token);}catch(IOException){}
        token.ThrowIfCancellationRequested();
        if(!ValidEndpoint(info)){await CheckInstall(token);throw new IOException("请在手机前台打开 Debug 应用，或点击「启动并连接」。");}
        var parts=info.Split(' ');var payload=JsonSerializer.SerializeToUtf8Bytes(new{version=1,packageID=package,uid,action,value,revision});
        var portText=await Run(["forward","tcp:0","localabstract:"+parts[0]],CancellationToken.None);
        if(!ushort.TryParse(portText,out var port)||port==0)throw new IOException("无法分配项目验证端口。");
        try
        {
            using var timeout=CancellationTokenSource.CreateLinkedTokenSource(token);timeout.CancelAfter(6500);
            using var client=new TcpClient();await client.ConnectAsync(IPAddress.Loopback,port,timeout.Token);
            var data=await Exchange(client.GetStream(),Encoding.UTF8.GetBytes(parts[1]),payload,timeout.Token);
            using var doc=JsonDocument.Parse(data);
            if(doc.RootElement.TryGetProperty("error",out var error)&&error.GetString() is {} reason)throw new IOException(reason[..Math.Min(reason.Length,160)]);
            return data;
        }
        catch(OperationCanceledException)when(!token.IsCancellationRequested)
        {
            throw new IOException("手机验证服务响应超时，请将对应 Debug 应用切到前台后刷新。");
        }
        finally{try{await Run(["forward","--remove","tcp:"+port],CancellationToken.None);}catch(IOException){}}
    }
    public static async Task<byte[]> Exchange(Stream stream,byte[] key,byte[] payload,CancellationToken token)
    {
        byte[] challenge=new byte[16];await stream.ReadExactlyAsync(challenge,token);
        byte[] Sign(byte direction,byte[] data)=>HMACSHA256.HashData(key,(byte[])[..challenge,direction,..data]);
        byte[] length=new byte[4];BinaryPrimitives.WriteInt32BigEndian(length,payload.Length);
        byte[] frame=[..length,..payload,..Sign(0,payload)];
        await stream.WriteAsync(frame,token);await stream.ReadExactlyAsync(length,token);
        int count=BinaryPrimitives.ReadInt32BigEndian(length);
        if(count is <1 or >524288)throw new IOException("手机返回了无效的数据长度。");
        byte[] reply=new byte[count],signature=new byte[32];
        await stream.ReadExactlyAsync(reply,token);await stream.ReadExactlyAsync(signature,token);
        if(!CryptographicOperations.FixedTimeEquals(signature,Sign(1,reply)))throw new IOException("手机会话校验失败，请重新连接。");
        return reply;
    }
}
