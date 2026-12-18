using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;
namespace LogcatMini.Core;

public static class LogAnalysis
{
    static readonly Regex TraceField=new("""(?<![a-z0-9_])["']?trace_id["']?\s*[:=]\s*(?:"([^"\\]+)"|'([^'\\]+)'|([A-Za-z0-9._:/+-]+)(?=$|[\s,;&}\])]))""",RegexOptions.IgnoreCase,TimeSpan.FromMilliseconds(100));
    public static string? Trace(LogRecord row)
    {
        if(!row.Message.Contains("trace_id",StringComparison.OrdinalIgnoreCase)||row.Message.Contains("<…>"))return null;
        string? result=null;
        try
        {
            foreach(Match m in TraceField.Matches(row.Message))
            {
                string id=m.Groups[1].Value+m.Groups[2].Value+m.Groups[3].Value;
                if(id.Length is 0 or >256 || id.ToLowerInvariant() is "null" or "nil" or "-" or "unknown" or "<private>"||result!=null&&id!=result)return null;
                result=id;
            }
        }catch(RegexMatchTimeoutException){return null;}
        return result;
    }
    public static bool Contains(LogRecord row,long id)=>row.Id==id||row.SourceIds?.Contains(id)==true;
    public static bool Since(LogRecord row,long? start)=>start==null||(row.SourceIds?[^1]??row.Id)>=start;
    public static TimeSpan? Interval(LogRecord a,LogRecord b)
    {
        if(a.Date.Length==0||a.Date!=b.Date)return null;
        static (string Clock,string Zone) Split(string t)=>t.IndexOfAny(['+','-']) is int i&&i>=0?(t[..i],t[i..]):(t,"");
        var x=Split(a.Time);var y=Split(b.Time);
        if(x.Zone!=y.Zone||!TimeOnly.TryParseExact(x.Clock,["HH:mm:ss.FFFFFFF","HH:mm:ss"],CultureInfo.InvariantCulture,DateTimeStyles.None,out var from)
           ||!TimeOnly.TryParseExact(y.Clock,["HH:mm:ss.FFFFFFF","HH:mm:ss"],CultureInfo.InvariantCulture,DateTimeStyles.None,out var to)||to<from)return null;
        return to-from;
    }
    public static string Elapsed(LogRecord a,LogRecord b)=>Interval(a,b) is {} t
        ? t.TotalSeconds<60?$"{t.TotalMilliseconds:0} ms":$"{t.TotalSeconds:0.000} s":"时间不可比";
    public sealed record ErrorGroup(string Title,string? Frame,LogRecord First,LogRecord Last,int Count)
    {
        public override string ToString()=>$"{Count} 次   {First.Time}  →  {Last.Time}   {First.Tag}  ·  {Title}"+(Frame==null?"":"\n"+Frame);
    }
    public static List<ErrorGroup> Groups(IReadOnlyList<LogRecord> rows)
    {
        Dictionary<(string,string,string?),ErrorGroup> grouped=[];
        for(int i=0;i<rows.Count;i++)
        {
            var r=rows[i];if(r.Level<Level.Error)continue;
            string title=r.Message.Trim();string? frame=null;bool crash=title.StartsWith("FATAL EXCEPTION"),cause=false;
            while(i+1<rows.Count)
            {
                var next=rows[i+1];
                if(next.Pid!=r.Pid||next.Tid!=r.Tid||next.Tag!=r.Tag||next.Level<Level.Error)break;
                string line=next.Message.Trim();
                if(line.StartsWith("at "))
                {
                    if(frame==null&&!new[]{"at android.","at java.","at kotlin.","at androidx.","at com.android."}.Any(p=>line.StartsWith(p)))frame=line;
                }
                else if(crash&&!cause&&line.StartsWith("Process:")){}
                else if(line.StartsWith("Caused by:")||crash&&!cause&&(line.Contains("Exception")||line.Contains("Error")))
                {title=line.Replace("Caused by: ","");frame=null;cause=true;}
                else break;
                i++;
            }
            string type=title.Split(':',2)[0];
            if(frame!=null&&(type.EndsWith("Exception")||type.EndsWith("Error")))title=type;
            var key=(r.Tag,title,frame);
            grouped[key]=grouped.TryGetValue(key,out var old)?old with {Last=r,Count=old.Count+1}:new(title,frame,r,r,1);
        }
        return grouped.Values.OrderByDescending(g=>g.Count).ThenBy(g=>g.First.Id).ToList();
    }
    public sealed record Difference(string Path,string? Before,string? After)
    {
        public override string ToString()=>$"{Path}    {Before??"（缺失）"}  →  {After??"（缺失）"}";
    }
    public static List<Difference> Compare(string before,string after,bool ignoreTime)
    {
        Dictionary<string,string> Flatten(string text)
        {
            if(text.Contains("<…>")||JsonLog.Parse(text) is not {} doc)throw new InvalidDataException("请选择两条包含完整 JSON 的记录。");
            int budget=8*1024*1024;
            Dictionary<string,string> result=[];
            void Visit(JsonNode node,string path)
            {
                if((budget-=Encoding.UTF8.GetByteCount(path))<0)throw new InvalidDataException("JSON 路径过长。");
                result[path]=node.IsContainer?$"{node.Container}{node.Closing}":node.Value;
                Dictionary<string,int> counts=[];
                for(int i=0;i<node.Children.Count;i++)
                {
                    var child=node.Children[i];var key=child.Key;
                    if(ignoreTime&&key?.ToLowerInvariant() is "\"time\"" or "\"ts\"" or "\"timestamp\"")continue;
                    int n=key==null?0:counts[key]=counts.GetValueOrDefault(key)+1;
                    Visit(child,path+(key==null?$"[{i}]":$"[{key}]"+(n>1?"#"+n:"")));
                }
            }
            for(int i=0;i<doc.Fragments.Count;i++)Visit(doc.Fragments[i].Root,"$"+(i+1));
            return result;
        }
        var left=Flatten(before);var right=Flatten(after);
        return left.Keys.Union(right.Keys).Order(StringComparer.Ordinal)
            .Select(k=>new Difference(k,left.GetValueOrDefault(k),right.GetValueOrDefault(k))).Where(d=>d.Before!=d.After).ToList();
    }
}
