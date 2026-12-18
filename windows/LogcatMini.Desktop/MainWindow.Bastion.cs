using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using LogcatMini.Core;
namespace LogcatMini.Desktop;

public sealed partial class MainWindow
{
    void OpenBastion(string package)
    {
        var win=Auxiliary("应用与跳板机",840,670);
        var source=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);var token=source.Token;var portal=new BastionPortal();
        var panel=new StackPanel{Margin=new Thickness(18),Spacing=10};
        var list=new ListBox{Height=150,ItemsSource=prefs.Bastions.ToArray()};
        var name=Input("应用名称");var id=Input("包名");var address=Input("跳板机 IPv4 / IPv6");
        id.Text=package;name.Text=metadata.GetValueOrDefault(package)?.Label;
        var user=Input("平台账号");var password=Input("密码");password.PasswordChar='●';user.Width=200;password.Width=190;
        var save=new CheckBox{Content="保存到 Windows 凭据管理器"};var note=new TextBlock{TextWrapping=TextWrapping.Wrap};
        var state=new TextBlock{Text="选择主机并刷新状态，或直接使用本机远程桌面连接。",TextWrapping=TextWrapping.Wrap};
        var cached=Environment.GetEnvironmentVariable("LOGCAT_MINI_DATA_DIR")==null?PortalCredential.Load():null;if(cached is {} login){user.Text=login.Name;password.Text=login.Password;save.IsChecked=true;}
        async Task Guard(Func<Task> action)
        {
            if(!panel.IsEnabled)return;panel.IsEnabled=false;
            try{await action();}catch(Exception e){note.Text=e.Message;}finally{panel.IsEnabled=true;}
        }
        BastionApp Read()
        {
            if(string.IsNullOrWhiteSpace(name.Text)||!AndroidPackage.ValidPackage(id.Text?.Trim()??""))throw new ArgumentException("请核对应用名和包名。");
            return new(name.Text.Trim(),id.Text!.Trim(),BastionApp.Ip(address.Text??""));
        }
        void Reload(){list.ItemsSource=prefs.Bastions.ToArray();Save();}
        void Select(BastionApp app){name.Text=app.Name;id.Text=app.Package;address.Text=app.Address;state.Text="尚未刷新 · "+app.Address;}
        list.SelectionChanged+=(_,_)=>{if(list.SelectedItem is BastionApp app)Select(app);};
        async Task Query(bool start)
        {
            var app=Read();var host=await portal.Lookup(app.Address,token);
            state.Text=host.PublicIp+"  ·  "+host.Label;
            if(!start||host.Status!="STOPPED")return;
            if(!await Confirm("打开云主机",$"确认启动 {app.Name} 的跳板机 {host.PublicIp}？可能产生云资源费用。",win,"开机"))return;
            await portal.Start(host,token);state.Text="开机请求已受理 · "+host.PublicIp;
            for(int i=0;i<12;i++){await Task.Delay(5000,token);var fresh=await portal.Lookup(app.Address,token);state.Text=host.PublicIp+"  ·  "+fresh.Label;if(fresh.Status is "RUNNING" or "ERROR")break;}
        }
        panel.Children.Add(list);panel.Children.Add(name);panel.Children.Add(id);panel.Children.Add(address);
        panel.Children.Add(Wrap(Button("保存应用",()=>_=Guard(()=>{
            var app=Read();if(list.SelectedItem is BastionApp old)prefs.Bastions.Remove(old);
            prefs.Bastions.RemoveAll(a=>a.Package==app.Package&&a.Address==app.Address);prefs.Bastions.Add(app);Reload();list.SelectedItem=app;return Task.CompletedTask;})),
            Button("新建",()=>{list.SelectedIndex=-1;name.Text=id.Text=address.Text="";}),
            Button("删除",()=>{if(list.SelectedItem is BastionApp old){prefs.Bastions.Remove(old);Reload();}}),
            Button("刷新状态",()=>_=Guard(()=>Query(false))),Button("开机…",()=>_=Guard(()=>Query(true))),
            Button("打开远程桌面",()=>_=Guard(()=>{Read().Connect();return Task.CompletedTask;}))));
        panel.Children.Add(state);panel.Children.Add(new TextBlock{Text="管理平台   "+(BastionPortal.Origin?.ToString()??"未设置 LOGCAT_MINI_BASTION_URL")+"   ·   远程桌面使用 Windows 自己的连接凭据。",TextWrapping=TextWrapping.Wrap});
        panel.Children.Add(Wrap(user,password,save));panel.Children.Add(Wrap(Button("验证并登录",()=>_=Guard(async()=>{
            var account=user.Text?.Trim()??"";var secret=password.Text??"";
            if(account.Length==0||secret.Length==0)throw new IOException("请填写平台账号和密码。");
            await portal.Login(account,secret,token);if(save.IsChecked==true)PortalCredential.Save(account,secret);else PortalCredential.Delete();
            note.Text="平台账号已验证。";
        })),Button("移除本机凭据",()=>_=Guard(()=>{PortalCredential.Delete();user.Text=password.Text="";portal.Dispose();portal=new BastionPortal();note.Text="已移除。";return Task.CompletedTask;}))));
        panel.Children.Add(note);win.Content=new ScrollViewer{Content=panel};
        win.Closed+=(_,_)=>{source.Cancel();portal.Dispose();source.Dispose();};win.Show(this);
    }
}
