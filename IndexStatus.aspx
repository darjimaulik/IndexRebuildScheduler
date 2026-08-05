<%@ Page Language="c#" Inherits="Sitecore.sitecore.admin.AdminPage" EnableEventValidation="false" AutoEventWireup="true" %>

<%@ Import Namespace="System.Globalization " %>
<%@ Import Namespace="Sitecore" %>
<%@ Import Namespace="Sitecore.DependencyInjection" %>
<%@ Import Namespace="Sitecore.Abstractions" %>
<%@ Import Namespace="System.Reflection" %>
<%@ Import Namespace="Sitecore.Collections " %>
<%@ Import Namespace="Newtonsoft.Json" %>
<%@ Import namespace="Microsoft.Extensions.DependencyInjection" %>
<%@ Import namespace="Sitecore.ContentSearch" %>
<%@ Import namespace="Sitecore.ContentSearch.Maintenance" %>
<%@ Import namespace="Sitecore.ContentSearch.Summary" %>

<%--

    Name: Maulik Darji
    Idea: I have created a Sitecore Index viewer.
            Added: XXXX XXXX

--%>



<!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 4.0 Transitional//EN">
<html>
<head>
    <title>Index Viewer by Maulik Darji</title>
    <link rel="Stylesheet" type="text/css" href="/sitecore/shell/themes/standard/default/WebFramework.css" />
    <link rel="Stylesheet" type="text/css" href="./default.css" />

    <style type="text/css">
        body {
            background-color: #fff;
            font-size: 12px;
        }

        .content {
            background-color: #fff;
            margin: 0 auto;
        }

        hr {
            border: 1px solid #000;
        }

        table {
            width: 100%;
            margin: 0 auto;
        }

        td {
            border-spacing: 1px;
            border-collapse: collapse;
            padding: 2px;
            /*color: #000*/
        }

        thead {
            background-color: antiquewhite;
            font-weight: bold;
        }

        .category {
            width: 50px;
        }

        .indexname {
            width: 200px;
            word-break: break-all;
        }

        .status, .queuetime, .processed , .documentcount{
            width: 120px;
            text-align: center;
        }
        .lastupdate {
            width: 160px;
            text-align: center;
        }
        .number {
            width: 80px;
        }



        .wf-container {
            width: 90% !important;
            margin: 0 auto;
        }



        .divTitle {
            padding: 10px;
            background-color: #fff;
            border-bottom: solid 1px #aaa;
            border-top: solid 1px white;
            text-align: center;
        }
    </style>
</head>
<body style="font-size: 14px">

    <form id="Form1" runat="server" class="wf-container">
        <div class="wf-content content">
            <div class="divTitle">
                <h1>
                    <a href="/sitecore/admin/">Administration Tools</a> - Index Viewer - by Maulik Darji
                </h1>
                <br />
                <asp:Literal runat="server" ID="lt"></asp:Literal>

                <br />

                <asp:Literal runat="server" ID="ltlMessage"></asp:Literal>

                <br />
                <asp:Button ID="btnRefresh" runat="server" Text="Refresh" BackColor="Green" ForeColor="White" Width="100px" Height="30px" />
                <br />
                
                <%
                    int iRefresh = 0;
                    int.TryParse(this.Request.QueryString["refresh"], out iRefresh);

                    string strRefresh = "";
                    if (iRefresh != 0)
                    {
                        strRefresh = $"refresh={iRefresh}";
                    }


                    string strSortQS = this.Request.QueryString["sort"];
                    string strSort = "";
                    if (string.IsNullOrEmpty(strSortQS))
                    {
                        strSort = "&sort=updated";
                    }
                %>
               
                <a href='indexstatus.aspx?<%=strRefresh%><%=strSort %>' class='refresh-link'>Change Sorting</a>
            </div>

            <script type="text/javascript">
                function getQueryString() {
                    var result = {}, queryString = location.search.substring(1), re = /([^&=]+)=([^&]*)/g, m;
                    while (m = re.exec(queryString)) {
                        result[decodeURIComponent(m[1])] = decodeURIComponent(m[2]);
                    }

                    return result;
                }

                var str = getQueryString()["refresh"];
                if (str != undefined) {
                    c = parseInt(str) * 1000;
                    setTimeout("document.location.href = document.location.href;", c);
                }
            </script>

            <div class="divTitle">
                <div <%--style="float: left; width: 200px; padding-top: 4px"--%>>
                    <h2>Index Status</h2>
                </div>

                <div style="clear: both; height: 1px">&nbsp;</div>
            </div>
            <div >

                <asp:Repeater ID="repIndexes" runat="server" DataSource="<%# GetIndexes %>" OnItemDataBound="repIndexes_ItemDataBound">
                    <HeaderTemplate>
                        <table>
                            <thead>
                                <td class="number">No</td>
                                <td class="indexname">Index Name</td>
                                <td class="status">Status</td>
                            <td class="lastupdate">Rebuild Time</td>
                            <td class="lastupdate">Last Updated</td>
                                <td class="processed">Item Processed per Second</td>
                                <td class="documentcount">Document Count</td>
                            </thead>
                    </HeaderTemplate>
                    <FooterTemplate>
                        </table>

                        <asp:Label ID="lblEmptyData" Text="No Data To Display" runat="server" Visible="false"> </asp:Label>

                    </FooterTemplate>
                    <ItemTemplate>
                        <tr style="background-color: white; color: <%# GetJobColor((Container.DataItem as LocalSearchIndex)) %>" title="<%# GetJobText((Container.DataItem as LocalSearchIndex)) %>">
                            <td class="number"><%# Container.ItemIndex + 1 %></td>
                            <td class="name">
                                <%# DataBinder.Eval(Container,"DataItem.IndexName") %>
                            </td>
                            <td class="status">
                                <%# Sitecore.StringUtil.Clip((Container.DataItem as LocalSearchIndex).Status, 50, true) %>
                            </td>
                            <td class="status">
                                <%# DataBinder.Eval(Container,"DataItem.RebuildTime") %>
                            </td>
                            <td class="indexedat">
                                <%# DataBinder.Eval(Container,"DataItem.LastIndexedAt") %>
                            </td>
                            <td class="processtime">
                                <%# DataBinder.Eval(Container,"DataItem.ItemProcessTime") %>
                            </td>
                            <td class="doccount">
                                <%# DataBinder.Eval(Container,"DataItem.DocumentCount") %>
                            </td>

                        </tr>
<%--                        IndexName = index.Name,
                        Status = "",
                        RebuildTime = FormatBuildTime(indexRebuildTime),
                        LastIndexedAt = GetLastUpdated(index),
                        ItemProcessTime = rebuildThroughputTime.ToString(),
                        DocumentCount = indexSummary.NumberOfDocuments--%>

                    </ItemTemplate>
                </asp:Repeater>
            </div>

            <br />
            <hr />

        </div>


    </form>
</body>
</html>

<script runat="server">

    void Page_Load(object sender, System.EventArgs e)
    {
        repIndexes.DataBind();

        StringBuilder stringBuilder = new StringBuilder();
        this.ShowRefreshStatus(stringBuilder);
        this.lt.Text = stringBuilder.ToString();
    }

    protected override void OnInit(EventArgs e)

    {

        CheckSecurity(true); //Required!

        base.OnInit(e);
    }


    private string GetIndexDisplay()
    {
        //        ISearchIndex[] array = ContentSearchManager.Indexes.Where<ISearchIndex>((Func<ISearchIndex, bool>) (index => this._indexState.IsIndexOn(index.Name))).ToArray<ISearchIndex>();

        ISearchIndex[] array = ContentSearchManager.Indexes.ToArray<ISearchIndex>();
        string result = $"<h3>Index List</h3><ul>";

        foreach (var index in array)
        {
            result += $"<li>{index.Name} - Build Time is {FormatBuildTime(GetIndexRebuildTime(index))}</li>"; // Customize output
        }
        result += "</ul>";

        return result;
        //this.BuildIndexList((IReadOnlyCollection<ISearchIndex>) array);
        //this.BuildStatistic(array);

    }

    public ICollection<LocalSearchIndex> GetIndexes
    {
        get
        {
            var AllIndexes = ContentSearchManager.Indexes.ToArray<ISearchIndex>();
            var sortQuery = Request.QueryString["sort"];
            // Response.Write(sortQuery);

            var ReturnIndexes = new List<LocalSearchIndex>();
            var sortIndexes = new List<ISearchIndex>();
            if (!string.IsNullOrEmpty( sortQuery) && sortQuery.ToLower() == "updated")
            {
                sortIndexes = AllIndexes.OrderByDescending(i => GetLastUpdated(i)).ToList();
            }
            else
            {
                sortIndexes = AllIndexes.OrderBy(i => i.Name).ToList();
            }
            foreach (var index in sortIndexes)
            {

                int? indexRebuildTime = GetIndexRebuildTime(index);
                ISearchIndexSummary indexSummary = this.GetIndexSummary(index);
                if (indexSummary == null)
                    continue;
                float rebuildThroughputTime = GetRebuildThroughputTime(indexSummary.NumberOfDocuments, indexRebuildTime ?? 0);

                var localIndex = new LocalSearchIndex
                {
                    IndexName = index.Name,
                    Status = FormatBuildTime(indexRebuildTime) == " Never Run " ? "Never Run" : "Index Built",
                    RebuildTime = FormatBuildTime(indexRebuildTime),
                    LastIndexedAt = GetLastUpdated(index),
                    ItemProcessTime = rebuildThroughputTime.ToString(),
                    DocumentCount = indexSummary.NumberOfDocuments
                };
                ReturnIndexes.Add(localIndex);
            }
            return ReturnIndexes;
        }
    }


    private static int? GetIndexRebuildTime(ISearchIndex index)
    {
        string s = index.PropertyStore.Get(IndexProperties.RebuildTime);
        int result;
        return string.IsNullOrEmpty(s) ? new int?() : new int?(int.TryParse(s, out result) ? result : 0);
    }
    private static DateTime? GetLastUpdated(ISearchIndex index)
    {
        string isoDate = index.PropertyStore.Get(IndexProperties.LastUpdatedKey);
        DateTime dtUpdated = string.IsNullOrEmpty(isoDate) ? new DateTime() : DateUtil.IsoDateToDateTime(isoDate, DateTime.MinValue);

        TimeZoneInfo easternZone = TimeZoneInfo.FindSystemTimeZoneById("Eastern Standard Time");
        return TimeZoneInfo.ConvertTimeFromUtc(dtUpdated, easternZone);
    }

    private static float GetRebuildThroughputTime(long numberOfDocuments, int indexRebuildTime)
    {
        long num1 = numberOfDocuments;
        int num2 = indexRebuildTime / 1000;
        return num1 < 1L || num2 < 1 ? 0.0f : (float) num1 * 1f / (float) num2;
    }
    protected void repIndexes_ItemDataBound(object sender, RepeaterItemEventArgs e)
    {
        if (repIndexes.Items.Count < 1)
        {
            if (e.Item.ItemType == ListItemType.Footer)
            {
                Label lblFooter = (Label)e.Item.FindControl("lblEmptyData");
                lblFooter.Visible = true;
            }
        }
    }

    private ISearchIndexSummary GetIndexSummary(ISearchIndex index)
    {

        if (!(index is IIndexSummarySource indexSummarySource))
            throw new InvalidOperationException("Cannot get summary for the '" + index.Name + "' index.");
        return indexSummarySource.GetClient()?.RequestSummary();
    }

    protected string GetJobText(LocalSearchIndex index)
    {
        //return "Maulik";
        return $"{index.IndexName}\n\n{index.Status}\n\n{GetJobMessages(index)}";
    }

    protected string GetJobMessages(LocalSearchIndex index)
    {
        return "";
    }
    protected string GetJobColor(LocalSearchIndex index)
    {
        if (index.Status == "Never Run")
        {
            return "#731111";
        }


        //if (job.IsDone)
        //{
        return "#737373";
        //}
        //else if (job.Status.State == JobState.Queued)
        //{
        //    return "#00f";
        //}
        //return "Green";
    }







    protected void ShowRefreshStatus(StringBuilder stringBuilder)
    {
        int result;
        int.TryParse(this.Request.QueryString["refresh"], out result);
        stringBuilder.Append(string.Format("Last updated: {0}. ", (object)DateTime.Now.ToString((IFormatProvider)CultureInfo.InvariantCulture)));
        int[] numArray = new int[7] { 1, 2, 5, 10, 20, 30, 60 };
        stringBuilder.Append(string.Format("<br />Refresh each <a href='indexstatus.aspx' class='refresh-link {0}'>No Refresh</a>", result == 0 ? (object)"refresh-selected" : (object)string.Empty));

        string strSortQS = this.Request.QueryString["sort"];
        string strSort = "";
        if (!string.IsNullOrEmpty(strSortQS))
        {
            strSort = "&sort=updated";
        }

        foreach (int num in numArray)
        {
            string strResult = result == num ? "refresh-selected" : string.Empty;
            string strLink = $", <a href='indexstatus.aspx?refresh={num}{strSort}' class='refresh-link {strResult}'>{num} sec</a>";
            //string strLink = string.Format(", <a href='indexstatus.aspx?refresh={0}' class='refresh-link {1}'>{0} sec</a>", (object)num, (object)strResult);
            stringBuilder.Append(strLink);
        }
        stringBuilder.Append("<br /><br />");
    }

    private string FormatBuildTime(int? buildTimeMs)
    {
        if (buildTimeMs.HasValue)
        {
            int? nullable1 = buildTimeMs;
            int num1 = 0;
            if (!(nullable1.GetValueOrDefault() == num1 & nullable1.HasValue))
            {
                nullable1 = buildTimeMs;
                int? nullable2 = nullable1.HasValue ? new int?(nullable1.GetValueOrDefault() / 1000) : new int?();
                nullable1 = nullable2;
                int num2 = 120;
                if (nullable1.GetValueOrDefault() < num2 & nullable1.HasValue)
                {
                    nullable1 = buildTimeMs;
                    return string.Format("{0} {1}", (object) (nullable1.HasValue ? new int?(nullable1.GetValueOrDefault() / 1000) : new int?()), "seconds");
                }
                nullable1 = nullable2;
                int num3 = 120;
                if (nullable1.GetValueOrDefault() >= num3 & nullable1.HasValue)
                {
                    nullable1 = nullable2;
                    int num4 = 3600;
                    if (nullable1.GetValueOrDefault() < num4 & nullable1.HasValue)
                    {
                        nullable1 = buildTimeMs;
                        return string.Format("{0} {1}", (object) (nullable1.HasValue ? new int?(nullable1.GetValueOrDefault() / 1000 / 60) : new int?()), ("minutes"));
                    }
                }
                nullable1 = nullable2;
                int num5 = 3600;
                if (nullable1.GetValueOrDefault() >= num5 & nullable1.HasValue)
                {
                    nullable1 = buildTimeMs;
                    return string.Format("{0} {1}", (object) (nullable1.HasValue ? new int?(nullable1.GetValueOrDefault() / 1000 / 60 / 60) : new int?()), ("hours"));
                }
                nullable1 = buildTimeMs;
                return string.Format("{0} {1}", (object) (nullable1.HasValue ? new int?(nullable1.GetValueOrDefault() / 1000) : new int?()), ("seconds"));
            }
        }
        return " " + "Never Run" + " ";
    }

    public class LocalSearchIndex
    {
        public string IndexName { get; set; }
        public string Status{ get; set; }
        public string RebuildTime{ get; set; }
        public DateTime? LastIndexedAt { get; set; }
        public string ItemProcessTime { get; set; }
        public long DocumentCount { get; set; }
    }

</script>
