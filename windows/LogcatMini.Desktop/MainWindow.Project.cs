using Avalonia;
using Avalonia.Controls;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Threading;
using LogcatMini.Core;
namespace LogcatMini.Desktop;

public sealed partial class MainWindow
{
    Window? projectWindow;
    void OpenProject(string package)
    {
        if(ReadyDevice() is not {} target||adb==null){SetStatus("请先选择已授权的设备。");return;}
        if(packages.FirstOrDefault(p=>p.Id==package) is not {} app){SetStatus("请在左侧选中接入项目验证的 Debug 应用，或右键该应用。");return;}
        SelectPackage(package);projectWindow?.Close();
        var key=SessionKey;var client=adb;
        ProjectBridge bridge;
        try{bridge=new(client,target.Serial,app);}catch(Exception e){SetStatus(e.Message);return;}
        var window=projectWindow=Auxiliary("项目验证 · "+target.Name,940,760);
        var cancellation=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);var token=cancellation.Token;
        var timer=new DispatcherTimer{Interval=TimeSpan.FromSeconds(2)};
        var grid=new Grid{RowDefinitions=new RowDefinitions("Auto,Auto,*,Auto,Auto"),Margin=new Thickness(18)};
        var details=new StackPanel{Spacing=10,Margin=new Thickness(0,12,6,12)};
        var information=new SelectableTextBlock{TextWrapping=TextWrapping.Wrap,LineHeight=22,Text=$"{target}  ·  {app.Id}"};
        var summary=new TextBlock{TextWrapping=TextWrapping.Wrap,Margin=new Thickness(0,8)};
        var history=new List<string>();var changes=new ComboBox{PlaceholderText="本次连接记录",HorizontalAlignment=HorizontalAlignment.Stretch};
        ProjectState? current=null;bool busy=false,connected=false;
        bool Matches()=>!token.IsCancellationRequested&&adb==client&&ReadyDevice()?.Serial==target.Serial&&SessionKey==key&&packages.Any(p=>p==app);
        void Log(string text)
        {
            history.Insert(0,$"{DateTime.Now:HH:mm:ss}   {text}");
            if(history.Count>30)history.RemoveAt(30);changes.ItemsSource=history.ToArray();changes.SelectedIndex=0;
        }
        void Logs(string? code)
        {
            if(!Matches())return;
            contextRows=null;
            ShowScope(BaseRows.Where(r=>code==null?r.Tag=="ProjectCheck":r.Message.Contains(code,StringComparison.OrdinalIgnoreCase)).ToList(),code??"ProjectCheck");
            Activate();
        }
        async Task Refresh(string? action=null,string value="",bool launch=false,bool poll=false)
        {
            if(busy||token.IsCancellationRequested)return;
            if(!Matches()){timer.Stop();summary.Text="目标已切换。请在当前应用上重新打开项目验证。";details.IsEnabled=false;connected=false;return;}
            var snapshot=current;
            if(action!=null&&(!connected||snapshot==null||!snapshot.Allows(action,value))){summary.Text="状态已更改，请刷新后重试。";return;}
            busy=true;
            if(!poll)details.IsEnabled=false;
            try
            {
                if(action!=null&&snapshot!=null)
                {
                    string? warning=action switch
                    {
                        "start" or "retry"=>"将调用应用真实的上报、广告及领奖流程，可能改变账号状态和余额。关闭窗口不会停止任务。",
                        "production" or "test"=>"将切换接口环境至 "+(snapshot.TargetHost??(snapshot.Test?"正式服":"测试服"))+"。",
                        "setBalance"=>"仅修改当前账号和环境的本机显示余额为 "+value+"，不改变服务端钱包。",
                        "clearBalance"=>"将清除本地余额覆盖并恢复服务端显示。",
                        "adjustPage"=>"此工具可能恢复待发事件，UA 可能发往 Adjust 正式项目。",
                        "resetDialog"=>"将在手机打开确认框。手机确认后将启用新身份并清理部分本地状态。",
                        "ads" when value=="on"=>"模拟广告仍可能向当前环境登记收入。",
                        "scenario"=>"将同步语言、国家，并开启模拟广告与详细日志。",
                        _=>null
                    };
                    if(warning!=null&&!await Confirm("确认项目操作",$"{target.Name}  ·  {package}\n{snapshot.Host}   ·   {snapshot.Account}\n{warning}",window,"继续"))return;
                    if(!Matches())return;
                    await bridge.Perform(snapshot,action,value,token);
                    Log("已收到回执 · "+action);await Task.Delay(450,token);
                }
                if(launch){await bridge.Launch(token);await Task.Delay(700,token);}
                var fresh=await bridge.Read(token);
                if(!Matches())return;
                bool rebuild=!connected||current?.Revision!=fresh.Revision||current?.Screen!=fresh.Screen||action!=null||current?.Check!=null||!poll;
                if(!connected)Log("已连接 · "+fresh.Product);
                else if(current?.Revision!=fresh.Revision)Log((fresh.Screen??"应用")+" · "+fresh.Host);
                current=fresh;connected=true;
                information.Text=$"{target}   ·   {app.Id}   ·   UID {app.Uid}\n{fresh.AppName??fresh.Product}   {fresh.VersionName}   /   {fresh.Channel}   ·   {fresh.Account}   ·   {fresh.Screen}\n{(fresh.Test?"测试服":"正式服")}   {fresh.Host}";
                summary.Text=$"{DateTime.Now:HH:mm:ss} 已同步"+(!fresh.StableReads&&fresh.Check?.Running!=true?" · 旧版应用请手动刷新":"")+(fresh.Occupied?" · 在手机工具中完成操作后返回":"");
                if(rebuild)Render(fresh);
                if(action!=null&&ProjectState.Tools.Contains(action)&&fresh.ActiveTool==action&&fresh.ToolScope==snapshot?.ToolScope&&mirror==null)ToggleMirror();
                timer.Interval=TimeSpan.FromSeconds(fresh.Check?.Running==true?1:2);
            }
            catch(Exception e)
            {
                if(token.IsCancellationRequested)return;
                connected=false;summary.Text=(action==null?"读取失败 · ":"请在手机核对结果，不自动重发 · ")+e.Message;
            }
            finally{busy=false;details.IsEnabled=connected&&Matches();}
        }
        void Render(ProjectState state)
        {
            details.Children.Clear();
            Button ActionButton(string title,string action,string value="")
            {
                var b=Button(title,()=>_=Refresh(action,value));b.IsEnabled=state.Allows(action,value);return b;
            }
            details.Children.Add(Wrap(ActionButton("打开手机调试页","settingsPage"),ActionButton(state.Test?"切到正式服":"切到测试服",state.Test?"production":"test"),
                ActionButton("打开手机自检页","open"),Button("操作日志",()=>Logs(null))));
            if(!state.OnPage)
            {
                foreach(var control in state.Controls)
                {
                    var title=new TextBlock{Text=control.Title,Width=200,TextWrapping=TextWrapping.Wrap,VerticalAlignment=VerticalAlignment.Center};
                    if(control.Options.Length==0)
                    {
                        string next=control.Value=="on"?"off":"on";
                        details.Children.Add(Horizontal(title,ActionButton(next=="on"?"已关闭 · 开启":"已开启 · 关闭",control.Id,next)));
                    }
                    else
                    {
                        var select=new ComboBox{ItemsSource=control.Options,SelectedItem=control.Options.FirstOrDefault(o=>o.Id==control.Value),Width=245};
                        var row=Wrap(title,select,Button("应用",()=>{if(select.SelectedItem is ProjectOption value)_=Refresh(control.Id,value.Id);}));
                        if(control.Id=="language"&&state.Allowed.Contains("scenario"))row.Children.Add(Button("快速配置",()=>{if(select.SelectedItem is ProjectOption choice)_=Refresh("scenario",choice.Id);}));
                        details.Children.Add(row);
                    }
                }
                if(state.Wallet is {} wallet)
                {
                    var amount=Input("非负金币数");amount.Width=200;amount.Text=wallet.Local??"";
                    details.Children.Add(new TextBlock{Text="测试余额 · 本地覆盖 "+(wallet.Local??"无")+"   /   手机缓存 "+(wallet.Cached??"未读取")});
                    details.Children.Add(Wrap(amount,ActionButton("读取缓存","inspectBalance"),Button("修改显示余额",()=>{
                        if(ProjectWallet.Normalize(amount.Text??"") is {} n)_=Refresh("setBalance",n);else summary.Text="请输入非负金币数，整数最多 18 位，小数最多 8 位。";}),ActionButton("恢复服务端显示","clearBalance")));
                }
                details.Children.Add(Wrap(ActionButton("Adjust 测试","adjustPage"),ActionButton("Cloud Config","cloudConfig"),ActionButton("Cloud Command","cloudCommand"),ActionButton("重置 Beyla ID…","resetDialog")));
            }
            if(state.Check is {} check)
            {
                details.Children.Add(new TextBlock{Text=$"{(check.Running?"运行中":check.Restoring?"恢复中":"自检记录")}  ·  共 {check.Count}   通过 {check.Passed}   失败 {check.Failed}   ·   余额 {check.Before} → {check.After}"+
                    (check.HistoryError||check.BalanceError||check.InitializationFailed?"   ·   部分数据获取失败":"")});
                details.Children.Add(Wrap(ActionButton("全部自检…","start"),ActionButton("重试失败项…","retry"),ActionButton("停止后续任务","stop"),ActionButton("退出自检页","exit")));
                foreach(var row in check.Rows.OrderByDescending(r=>r.Status=="FAILED"))
                    details.Children.Add(Wrap(Button("查日志",()=>Logs(row.Code)),new TextBlock{Text=row.ToString(),TextWrapping=TextWrapping.Wrap,MaxWidth=700,VerticalAlignment=VerticalAlignment.Center}));
            }
        }
        var commands=Wrap(Button("刷新",()=>_=Refresh()),Button("启动并连接",()=>_=Refresh(launch:true)),Button("打开 / 关闭投屏",()=>{if(Matches())ToggleMirror();}));
        commands.Margin=new Thickness(0,10,0,0);
        At(grid,information,0);At(grid,commands,1);At(grid,new ScrollViewer{Content=details},2);At(grid,summary,3);At(grid,changes,4);
        timer.Tick+=(_,_)=>{if(!connected||current?.StableReads==true||current?.Check?.Running==true)_=Refresh(poll:true);};
        window.Closed+=(_,_)=>{timer.Stop();cancellation.Cancel();cancellation.Dispose();projectWindow=null;};
        window.Content=grid;window.Show(this);timer.Start();_=Refresh();
    }
}
