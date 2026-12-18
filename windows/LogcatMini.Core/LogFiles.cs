using System.Text;
using System.Text.RegularExpressions;
namespace LogcatMini.Core;

public static class LogFiles
{
    const int MiB=1024*1024;
    const string Keys=@"access[_-]?token|refresh[_-]?token|id[_-]?token|token|auth(?:orization)?|cookie|set-cookie|password|passwd|secret|api[_-]?key|gaid|idfa|adid|advertising[_-]?id|android[_-]?id|imei|udid|serial(?:number)?|device(?:[_-]?id)?|s";
    static Regex Rule(string pattern)=>new(pattern,RegexOptions.IgnoreCase|RegexOptions.CultureInvariant,TimeSpan.FromMilliseconds(100));
    static readonly Regex Headers=Rule(@"\b(authorization|proxy-authorization|set-cookie|cookie)\s*[:=]\s*[^\r\n]*");
    static readonly Regex Pairs=Rule("""(?<![\w-])(["']?(?:"""+Keys+""")["']?\s*[:=]\s*)("(?:[^"\\]|\\.)*"|'[^']*'|[^\s,;&}\]]+)""");
    static readonly Regex Encoded=Rule("""(?<![\w-])(?:%22|\\")?(?:"""+Keys+""")(?:%22|\\")?(?:%3a|%3d|\s*:\s*(?:\\"|%22))""");
    public static string Mask(string line)
    {
        const string hidden="[已隐藏含复杂或编码敏感字段的记录]";
        try
        {
            if(Encoded.IsMatch(line))return hidden;
            bool hide=false;
            string masked=Pairs.Replace(Headers.Replace(line,"$1: ***"),m=>{
                string v=m.Groups[2].Value;
                if(v[0] is '{' or '['||v[0] is '"' or '\''&&(v.Length<2||v[^1]!=v[0]))hide=true;
                return m.Groups[1].Value+(v[0]=='"'?"\"***\"":"***");
            });
            return hide?hidden:masked;
        }catch(RegexMatchTimeoutException){return hidden;}
    }
    public static string RedactedText(IReadOnlyList<LogRecord> rows,bool preview)
    {
        if(!preview&&rows.Count>10000)throw new InvalidOperationException("复制上限为 1 万条，请改用脱敏导出。");
        var text=new StringBuilder();int bytes=0;
        foreach(var row in rows.Take(preview?100:10000))
        {
            string line=Mask(row.FullText);bytes+=Encoding.UTF8.GetByteCount(line)+Environment.NewLine.Length;
            if(preview&&bytes>65536){text.Append("… 其余内容未预览");break;}
            if(bytes>16*MiB)throw new InvalidOperationException("复制上限为 16 MiB，请改用脱敏导出。");
            text.AppendLine(line);
        }
        return text.ToString();
    }
    public static void Export(string path,IReadOnlyList<LogRecord> rows,string device,string package,bool mask,IProgress<int>? progress=null,CancellationToken token=default)
    {
        string temporary=Path.Combine(Path.GetDirectoryName(Path.GetFullPath(path))!,".logcat-"+Guid.NewGuid()+".tmp");
        try
        {
            using(var writer=new StreamWriter(new FileStream(temporary,FileMode.CreateNew,FileAccess.Write,FileShare.None),new UTF8Encoding(false),128*1024))
            {
                static string Clean(string t)=>t.Replace('\r',' ').Replace('\n',' ');
                writer.WriteLine($"# Logcat Mini | device={(mask?"***":Clean(device))} | package={(package.Length==0?"all":mask?Mask(Clean(package)):Clean(package))}");
                for(int i=0;i<rows.Count;i++)
                {
                    token.ThrowIfCancellationRequested();
                    writer.WriteLine(mask?Mask(rows[i].FullText):rows[i].FullText);
                    if(i%2048==0)progress?.Report(i);
                }
            }
            token.ThrowIfCancellationRequested();File.Move(temporary,path,true);progress?.Report(rows.Count);
        }finally{File.Delete(temporary);}
    }
    public static LogBuffer Read(string path,IEnumerable<MergeRule> rules,CancellationToken token=default)
    {
        using var input=File.OpenRead(path);
        if(input.Length>256*MiB)throw new InvalidDataException("文件上限为 256 MiB。");
        var result=new LogBuffer(rules);
        var utf8=new UTF8Encoding(false,true);using var line=new MemoryStream();
        var chunk=new byte[128*1024];long id=0;LogRecord? previous=null;
        void Consume()
        {
            var span=line.GetBuffer().AsSpan(0,(int)line.Length);
            if(span.Contains((byte)0))throw new InvalidDataException("请使用 UTF-8 文本文件。");
            var value=utf8.GetString(span).TrimEnd('\r');line.SetLength(0);
            if(id==0){value=value.TrimStart('\ufeff');if(value.StartsWith("# Logcat Mini |"))return;}
            if(++id>1000000)throw new InvalidDataException("文件超过 100 万行。");
            var row=LogParser.Parse(value,id)??new(id,previous?.Date??"",previous?.Time??"",previous?.Pid??"",previous?.Tid??"",previous?.Level??Level.Verbose,previous?.Tag??"文本",value,value);
            result.Append([row]);previous=row;
        }
        int n;
        while((n=input.Read(chunk))>0)
        {
            token.ThrowIfCancellationRequested();
            for(int offset=0;offset<n;)
            {
                int end=Array.IndexOf(chunk,(byte)10,offset,n-offset);
                line.Write(chunk,offset,(end<0?n:end)-offset);
                if(line.Length>8*MiB)throw new InvalidDataException("单行上限为 8 MiB。");
                if(end<0)break;
                Consume();offset=end+1;
            }
        }
        if(line.Length>0)Consume();return result;
    }
}
