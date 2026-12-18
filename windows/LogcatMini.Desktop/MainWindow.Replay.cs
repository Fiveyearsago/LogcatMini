using System.Security.Cryptography;
using System.Text.RegularExpressions;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.Primitives;
using Avalonia.Input;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Platform.Storage;
using LogcatMini.Core;

namespace LogcatMini.Desktop;
public sealed partial class MainWindow
{
    // All request windows in this process edit the same history, including those opened from offline logs.
    static readonly Lazy<ReplayHistory> ReplayStore=new(ReplayHistory.Load);
    void OpenReplay(LogRecord? row,bool showPacket=false)
    {
        var win=Auxiliary("模拟请求与历史",1180,850);win.MinWidth=820;win.MinHeight=590;
        var cancel=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        var token=cancel.Token;
        var rootGrid=new Grid{ColumnDefinitions=new ColumnDefinitions("245,*"),Margin=new Thickness(16)};
        var history=new Grid{RowDefinitions=new RowDefinitions("Auto,*,Auto,*,Auto"),Margin=new Thickness(0,0,14,0)};
        var saved=new ListBox();var sent=new ListBox();ReplayResult? baseline=null;ReplayRequest? editing=null;
        var editor=new Grid{RowDefinitions=new RowDefinitions("*,Auto,*,Auto")};
        var form=new StackPanel{Spacing=7};
        var name=Input("接口名称");var method=new ComboBox{ItemsSource=ReplayRequest.Methods,SelectedIndex=0,Width=115};
        var url=Input("完整 HTTP / HTTPS 地址");var headers=DocumentBox();headers.PlaceholderText="请求头，每行 Header: value";
        var body=DocumentBox();body.PlaceholderText="Request Body（GET / HEAD 忽略）";body.Height=140;headers.Height=84;
        var info=new TextBlock{TextWrapping=TextWrapping.Wrap,Margin=new Thickness(0,6),Text="发送会调用真实接口，并在本机记录请求和响应。请先核对地址、请求头及正文。"};
        var location=new ComboBox{ItemsSource=new[]{"JSON Body","表单 Body","URL 查询参数"},SelectedIndex=0};
        var mode=new ComboBox{ItemsSource=new[]{"old","new"},SelectedIndex=0};
        var packet=DocumentBox();packet.PlaceholderText="s 密文，可粘贴或从当前请求提取";
        var plain=DocumentBox();plain.PlaceholderText="解密后可编辑，写回后才会影响发送内容。";
        var packetPanel=new StackPanel{Spacing=6};RSA? rsa=null;bool busy=false;
        var viewer=new ScrollViewer{HorizontalScrollBarVisibility=ScrollBarVisibility.Auto,VerticalScrollBarVisibility=ScrollBarVisibility.Auto};
        var response=new DetailCanvas{Palette=colors,Viewer=viewer,TextSize=prefs.FontSize};viewer.Content=response;
        var responseHeaders=DocumentBox("",true);
        var find=Input("查找响应");find.Width=150;
        var title=new TextBlock{Text="响应",VerticalAlignment=VerticalAlignment.Center};
        var store=ReplayStore.Value;WrapPanel responseBar;
        var formView=new ScrollViewer{Content=form};
        void Reload(){saved.ItemsSource=store.Saved.ToArray();sent.ItemsSource=store.Sent.ToArray();}
        void SaveHistory(){try{store.Save();Reload();}catch(Exception e){info.Text="历史保存失败 · "+e.Message;}}
        ReplayRequest Read()=>new(name.Text??"",method.SelectedItem as string??"GET",url.Text??"",headers.Text??"",body.Text??"");
        void Display(ReplayResult? result)
        {
            string value=result?.Error??result?.Body??"";
            response.JsonMode=true;response.Query=find.Text??"";response.SetRecord(new(1,"","","","",Level.Info,"HTTP",value,value));
            viewer.Offset=default;responseHeaders.Text=result?.Headers??"";
            title.Text=result==null?"响应":$"HTTP {result.Status}  ·  {result.Milliseconds} ms"+(result.Truncated?" · 仅前 2 MiB":"");
        }
        void Load(ReplayRequest r,ReplayResult? result=null,bool edit=false)
        {
            if(!string.IsNullOrEmpty(plain.Text)){info.Text="请先写回或清空明文。";return;}
            editing=edit?r:null;name.Text=r.Name;method.SelectedItem=r.Method;url.Text=r.Url;headers.Text=r.Headers;body.Text=r.Body;
            location.SelectedIndex=!r.SendsBody?2:r.Body.TrimStart().StartsWith('{')?0:1;
            packet.Text="";Display(result);
        }
        void SaveRequest()
        {
            var r=Read();if(r.Body.Length>4194304){info.Text="请求体超过限制。";return;}
            if(editing!=null)store.Saved.Remove(editing);editing=r;store.Saved.Insert(0,r);SaveHistory();
        }
        void Delete()
        {
            if(saved.SelectedItem is ReplayRequest r)store.Saved.Remove(r);
            else if(sent.SelectedItem is ReplayResult h)store.Sent.Remove(h);
            SaveHistory();
        }
        async Task Run(Func<Task> work)
        {
            if(busy)return;busy=true;form.IsEnabled=history.IsEnabled=false;
            try{await work();}catch(Exception e){info.Text=e.Message;}
            finally{busy=false;form.IsEnabled=history.IsEnabled=true;}
        }
        async Task Send()
        {
            var r=Read();using var check=r.Prepare();info.Text="正在发送…";
            ReplayResult result;
            try{result=await r.Send(token);}
            catch(Exception e){if(token.IsCancellationRequested)return;result=new(r,DateTime.Now,0,"","",0,Error:e.Message);}
            if(token.IsCancellationRequested)return;
            Display(result);info.Text=result.Error??"已收到响应。请求和响应仅保存在本机。";
            store.Sent.Insert(0,result);SaveHistory();
        }
        void Local(Action code){try{code();}catch(Exception e){info.Text=e.Message;}}
        string Cipher()=>!string.IsNullOrWhiteSpace(packet.Text)?packet.Text.Trim():Read().ReadS(location.SelectedIndex);
        void Write(bool encrypt)
        {
            if(string.IsNullOrEmpty(plain.Text))throw new IOException("请先填写明文。");
            string value=encrypt?ReplayPacket.Encrypt(plain.Text,rsa):plain.Text;
            var r=Read().WriteS(value,location.SelectedIndex);url.Text=r.Url;body.Text=r.Body;packet.Text=value;plain.Text="";
            info.Text="已写回，请核对 URL 和 Body。";
        }
        void Fullscreen()
        {
            bool full=history.IsVisible;history.IsVisible=formView.IsVisible=!full;
            rootGrid.ColumnDefinitions[0].Width=new GridLength(full?0:245);
            editor.RowDefinitions[0].Height=full?new GridLength(0):new GridLength(1,GridUnitType.Star);
        }
        packetPanel.Children.Add(Wrap(location,Button("提取 s",()=>Local(()=>packet.Text=Read().ReadS(location.SelectedIndex))),mode,
            Button("服务解密",()=>_=Run(async()=>{
                string value=Cipher();
                var warning=ReplayPacket.Endpoint.StartsWith("http:",StringComparison.OrdinalIgnoreCase)?"HTTP 传输未加密。":"";
                if(await Confirm("服务解密 s",warning+"请确认允许将当前 s 发送至以下服务。\n"+ReplayPacket.Endpoint,win,"发送"))
                    plain.Text=await ReplayPacket.Service(value,(string)mode.SelectedItem!,token);
            })),Button("本机解密",()=>Local(()=>plain.Text=ReplayPacket.Decrypt(Cipher(),rsa))),
            Button("导入 PEM",()=>_=Run(async()=>{
                var file=(await win.StorageProvider.OpenFilePickerAsync(new(){AllowMultiple=false,Title="选择 RSA 公钥或私钥 PEM（仅本次窗口）"})).FirstOrDefault()?.TryGetLocalPath();
                if(file==null)return;if(new FileInfo(file).Length>65536)throw new IOException("PEM 文件过大。");
                var key=RSA.Create();try{key.ImportFromPem(await File.ReadAllTextAsync(file,token));}catch{key.Dispose();throw;}
                rsa?.Dispose();rsa=key;info.Text="已载入密钥，关闭此窗口时释放。";
            }))));
        packetPanel.Children.Add(packet);packetPanel.Children.Add(plain);
        packetPanel.Children.Add(Wrap(Button("加密并写回 s",()=>Local(()=>Write(true))),Button("明文写回 s",()=>Local(()=>Write(false))),
            Button("明文作为 JSON Body",()=>{if(Read().SendsBody){body.Text=plain.Text;plain.Text="";}else info.Text="GET / HEAD 不发送 Body。";}),Button("清空明文",()=>plain.Text="")));
        var endpoint=new Grid{ColumnDefinitions=new ColumnDefinitions("Auto,*")};At(endpoint,method,0);At(endpoint,url,0,1);
        form.Children.Add(Wrap(Button("发送请求",()=>_=Run(Send)),Button("保存请求",SaveRequest),Button("另存为新请求",()=>{editing=null;SaveRequest();}),Button("新建",()=>Load(new()))));
        form.Children.Add(name);form.Children.Add(endpoint);form.Children.Add(headers);form.Children.Add(body);
        form.Children.Add(new Expander{Header="s 解密 / 加密",Content=packetPanel,IsExpanded=showPacket,HorizontalAlignment=HorizontalAlignment.Stretch,HorizontalContentAlignment=HorizontalAlignment.Stretch});
        form.Children.Add(new Expander{Header="响应头",Content=responseHeaders,HorizontalAlignment=HorizontalAlignment.Stretch,HorizontalContentAlignment=HorizontalAlignment.Stretch});
        void LoadSaved(){if(saved.SelectedItem is ReplayRequest r)Load(r,edit:true);}
        void LoadSent(){if(sent.SelectedItem is ReplayResult r)Load(r.Request,r);}
        saved.SelectionChanged+=(_,_)=>{if(saved.SelectedItem!=null){sent.SelectedIndex=-1;LoadSaved();}};
        sent.SelectionChanged+=(_,_)=>{if(sent.SelectedItem!=null){saved.SelectedIndex=-1;LoadSent();}};
        var actions=Wrap(Button("设为基准",()=>{baseline=sent.SelectedItem as ReplayResult;info.Text=baseline==null?"先选择发送记录。":"基准 · "+baseline;}),
            Button("对比响应",()=>{if(baseline!=null&&sent.SelectedItem is ReplayResult h&&!h.Truncated&&!baseline.Truncated)CompareJson(baseline.Body,h.Body);else info.Text="请先选择两份完整响应。";}),Button("删除选中",Delete));
        At(history,new TextBlock{Text="已保存的请求",Margin=new Thickness(0,6)},0);At(history,saved,1);
        At(history,new TextBlock{Text="最近发送 · 最多 200 条",Margin=new Thickness(0,10)},2);At(history,sent,3);At(history,actions,4);
        find.TextChanged+=(_,_)=>{response.Query=find.Text??"";response.Find(1,true);};
        responseBar=Wrap(title,Button("原始 / 格式化",()=>{response.JsonMode=response.CanFormat&&!response.JsonMode;response.Refresh();}),
            Button("展开",()=>response.ExpandAll(true)),Button("折叠",()=>response.ExpandAll(false)),find,Button("下一处",()=>response.Find(1)),Button("复制",()=>_=Copy(response.CopyText)),Button("全屏 / 返回",Fullscreen));
        At(editor,formView,0);At(editor,responseBar,1);At(editor,viewer,2);At(editor,info,3);At(rootGrid,history,0);At(rootGrid,editor,0,1);
        win.Content=rootGrid;win.Closed+=(_,_)=>{cancel.Cancel();cancel.Dispose();rsa?.Dispose();};
        win.KeyDown+=(_,e)=>{if(e.Key==Key.Escape&&!history.IsVisible)Fullscreen();};
        Reload();
        Local(()=>{
            if(row==null)return;
            var imported=ReplayRequest.Import(row,BaseRows);Load(imported);
            if(showPacket)
            {
                try{packet.Text=imported.ReadS(location.SelectedIndex);}
                catch{var match=Regex.Match(row.Message,"""(?:^|[\s?&{,])["']?s["']?\s*[:=]\s*["']?([A-Za-z0-9+/%_=-]+)""",RegexOptions.None,TimeSpan.FromMilliseconds(100));if(match.Success)packet.Text=Uri.UnescapeDataString(match.Groups[1].Value);}
            }
        });
        win.Show(this);
    }
}
