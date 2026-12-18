using System.Diagnostics;
using System.Net;
using System.Net.Http.Json;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
namespace LogcatMini.Core;

public sealed record BastionApp(string Name,string Package,string Address)
{
    public static string Ip(string raw)
    {
        raw=raw.Trim();
        if(!IPAddress.TryParse(raw,out var ip)||raw.Contains('%')||
            ip.AddressFamily==System.Net.Sockets.AddressFamily.InterNetwork&&ip.ToString()!=raw)
            throw new ArgumentException("请填写完整的 IPv4 或 IPv6 地址，不含端口。");
        return ip.ToString();
    }
    public override string ToString()=>$"{Name}   ·   {Address}   ·   {Package}";
    public void Connect()
    {
        if(!OperatingSystem.IsWindows())throw new IOException("请在 Windows 上使用远程桌面。");
        string ip=Ip(Address);
        var start=new ProcessStartInfo(Path.Combine(Environment.SystemDirectory,"mstsc.exe")){UseShellExecute=false};
        start.ArgumentList.Add("/v:"+(ip.Contains(':')?"["+ip+"]":ip));Process.Start(start);
    }
}
public sealed record BastionHost(JsonElement Id,int Version,string PublicIp,string Status)
{
    public string Label=>Status switch{"RUNNING"=>"已开机","STOPPED"=>"已关机","STARTING"=>"开机中","STOPPING"=>"关机中","ERROR"=>"主机异常","NOT_FOUND"=>"未找到主机","DELETED"=>"已删除",_=>"状态未知"};
    public static BastionHost Match(JsonElement page,string address)
    {
        var all=page.GetProperty("list");
        if(page.GetProperty("total").GetInt32()!=all.GetArrayLength())throw new IOException("平台返回的列表不完整。");
        var matches=all.EnumerateArray().Where(x=>IPAddress.TryParse(x.GetProperty("publicIp").GetString(),out var ip)&&ip.ToString()==address).ToArray();
        if(matches.Length!=1)throw new IOException("未找到唯一匹配该 IP 的主机。");
        var m=matches[0];var id=m.GetProperty("id");int version=m.GetProperty("version").GetInt32();
        if(version<0||!Regex.IsMatch(id.ToString(),@"\A[1-9][0-9]{0,19}\z"))throw new IOException("平台返回的主机信息无效。");
        return new(id.Clone(),version,address,m.GetProperty("status").GetString()??"UNKNOWN");
    }
}
public sealed class BastionPortal : IDisposable
{
    // Freeze the server for this process so saved credentials cannot follow a changed destination.
    internal static Uri? ParseOrigin(string? value)
    {
        if (!Uri.TryCreate(value,UriKind.Absolute,out var url) || url.Scheme!=Uri.UriSchemeHttps ||
            url.UserInfo.Length!=0 || url.AbsolutePath!="/" || url.Query.Length!=0 || url.Fragment.Length!=0)
            return null;
        return url;
    }
    public static readonly Uri? Origin=ParseOrigin(Environment.GetEnvironmentVariable("LOGCAT_MINI_BASTION_URL"));
    readonly HttpClient client=new(new HttpClientHandler{AllowAutoRedirect=false,UseCookies=false}){BaseAddress=Origin,Timeout=TimeSpan.FromSeconds(30)};
    string? access;
    async Task<JsonElement> Call(string path,object? body,CancellationToken token)
    {
        if(Origin==null)throw new IOException("请设置 LOGCAT_MINI_BASTION_URL 为管理平台的 HTTPS 根地址并重启应用。");
        using var request=new HttpRequestMessage(body==null?HttpMethod.Get:HttpMethod.Post,path);
        if(access!=null)request.Headers.Add("Authorization",access);
        if(body!=null)request.Content=JsonContent.Create(body);
        using var reply=await client.SendAsync(request,token);
        if(!reply.IsSuccessStatusCode)throw new IOException($"平台未接受请求 · HTTP {(int)reply.StatusCode}");
        using var doc=JsonDocument.Parse(await reply.Content.ReadAsByteArrayAsync(token));
        if(doc.RootElement.GetProperty("code").ToString()!="200")throw new IOException("平台未接受请求，请核对账号、权限或重新登录。");
        return doc.RootElement.GetProperty("data").Clone();
    }
    public async Task Login(string userName,string password,CancellationToken token)
    {
        access=null;
        var data=await Call("/auth/login",new{userName,password},token);
        string? key=data.GetProperty("token").GetString();
        if(string.IsNullOrEmpty(key)||key.Length>16384||key.Any(char.IsControl))throw new IOException("登录未通过。");
        access=key;
    }
    public async Task<BastionHost> Lookup(string address,CancellationToken token)
    {
        string ip=BastionApp.Ip(address);
        if(access==null)throw new IOException("请先验证平台账号。");
        return BastionHost.Match(await Call("/system/bastion-host/list?pageNum=1&pageSize=100&publicIp="+Uri.EscapeDataString(ip),null,token),ip);
    }
    public async Task Start(BastionHost host,CancellationToken token)
    {
        if(access==null||host.Status!="STOPPED")throw new IOException("请刷新状态，仅已关机主机支持开机。");
        var result=await Call("/system/bastion-host/start",new{id=host.Id,version=host.Version},token);
        if(result.GetProperty("operationStatus").GetString()!="SUCCESS")throw new IOException("未能确认开机结果，请刷新。");
    }
    public void Dispose()=>client.Dispose();
}

// Generic credentials are scoped to the signed-in Windows user. Never put a password in settings.json.
public static class PortalCredential
{
    static string Target => "LogcatMiniWindows/Bastion/" +
        (BastionPortal.Origin?.GetLeftPart(UriPartial.Authority) ?? throw new IOException("请先设置管理平台地址。"));
    [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)]
    struct Credential
    {
        public uint Flags,Type;
        public string TargetName;
        public IntPtr Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint BlobSize;
        public IntPtr Blob;
        public uint Persist,AttributeCount;
        public IntPtr Attributes,TargetAlias;
        public string UserName;
    }
    [DllImport("advapi32.dll",CharSet=CharSet.Unicode,SetLastError=true)]static extern bool CredReadW(string name,uint type,uint flags,out IntPtr result);
    [DllImport("advapi32.dll",CharSet=CharSet.Unicode,SetLastError=true)]static extern bool CredWriteW(ref Credential item,uint flags);
    [DllImport("advapi32.dll",CharSet=CharSet.Unicode,SetLastError=true)]static extern bool CredDeleteW(string name,uint type,uint flags);
    [DllImport("advapi32.dll")]static extern void CredFree(IntPtr pointer);
    public static void Save(string name,string password)
    {
        if(!OperatingSystem.IsWindows())throw new IOException("凭据仅可保存到 Windows 凭据管理器。");
        var item=new Credential{Type=1,TargetName=Target,UserName=name,BlobSize=(uint)Encoding.Unicode.GetByteCount(password),Blob=Marshal.StringToCoTaskMemUni(password),Persist=2};
        try{if(!CredWriteW(ref item,0))throw new IOException("凭据保存失败。");}finally{Marshal.ZeroFreeCoTaskMemUnicode(item.Blob);}
    }
    public static (string Name,string Password)? Load()
    {
        if(BastionPortal.Origin==null||!OperatingSystem.IsWindows()||!CredReadW(Target,1,0,out var pointer))return null;
        try{var c=Marshal.PtrToStructure<Credential>(pointer);return (c.UserName,Marshal.PtrToStringUni(c.Blob,(int)c.BlobSize/2)??"");}
        finally{CredFree(pointer);}
    }
    public static void Delete()
    {
        if(OperatingSystem.IsWindows()&&!CredDeleteW(Target,1,0)&&Marshal.GetLastWin32Error()!=1168)throw new IOException("未能移除平台凭据。");
    }
}
