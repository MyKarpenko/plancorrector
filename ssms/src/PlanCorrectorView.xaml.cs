using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace PlanCorrector.Ssms
{
    /// <summary>The whole window. It knows nothing about SSMS: the host supplies the server and opens files.</summary>
    public partial class PlanCorrectorView : UserControl
    {
        const string RepoUrl = "https://github.com/MyKarpenko/plancorrector#install";

        ServerSource server;
        Snapshot data;
        bool filling;
        int loads, histories;   // a newer load or selection makes the older answer stale

        public Func<ServerSource> SelectServer { get; set; }
        public Action<string> OpenFile { get; set; }

        public PlanCorrectorView()
        {
            InitializeComponent();
            SetTheme(false);
            ShowNoServer();   // SSMS restores the window at startup without loading it
        }

        public void SetTheme(bool dark)
        {
            void Set(string key, string light, string night) =>
                Resources[key] = new SolidColorBrush((Color)ColorConverter.ConvertFromString(dark ? night : light));
            Set("Surface", "#ffffff", "#191919"); Set("Ink", "#191919", "#efefef"); Set("Muted", "#666666", "#9c9c9c");
            Set("Line", "#e7e7e7", "#303030"); Set("Hover", "#f0f4fa", "#2a2f36"); Set("Selected", "#d9e8fb", "#1f3a5c"); Set("Accent", "#2370cd", "#519ced");
            Chart.Dark = dark;
        }

        public Task ReloadAsync() => LoadAsync(null);

        async Task LoadAsync(string toolDatabase)
        {
            var load = ++loads;
            try
            {
                server = SelectServer?.Invoke();
                ServerText.Text = server?.Name ?? "";
                ToolText.Text = "";
                ToolPicker.Visibility = Visibility.Collapsed;
                if (server == null)
                {
                    ShowNoServer();
                    return;
                }
                RefreshButton.IsEnabled = false;
                ToolText.Text = "Loading...";
                var source = server;
                var loaded = await Task.Run(() => PlanCorrectorData.Load(source, toolDatabase));
                if (load != loads) return;
                data = loaded;
                ToolText.Text = "";
                if (!loaded.Installed)
                {
                    ShowMessage("PlanCorrector is not installed on this server",
                        "It finds plan regressions in Query Store and forces the better plan, on any edition. The repository has the scripts and the "
                        + "instructions. If it is installed, your login may not be able to see its tables.", true);
                    return;
                }
                Fill();
            }
            catch (Exception e)
            {
                if (load == loads) { ToolText.Text = ""; ShowMessage("Could not read this server", e.Message, false); }
            }
            finally { if (load == loads) RefreshButton.IsEnabled = true; }
        }

        void ShowNoServer() => ShowMessage("No server selected", "Connect to a SQL Server in Object Explorer, select it, then choose Refresh.", false);

        void ShowMessage(string title, string text, bool link)
        {
            MessageTitle.Text = title;
            MessageText.Text = text;
            LinkText.Visibility = link ? Visibility.Visible : Visibility.Collapsed;
            MessagePanel.Visibility = Visibility.Visible;
            DataPanel.Visibility = Visibility.Collapsed;
        }

        void Fill()
        {
            MessagePanel.Visibility = Visibility.Collapsed;
            DataPanel.Visibility = Visibility.Visible;

            var several = data.ToolDatabases.Count > 1;
            ToolText.Text = several ? "installed in" : "installed in " + data.ToolDatabase;
            ToolPicker.Visibility = several ? Visibility.Visible : Visibility.Collapsed;
            filling = true;
            ToolPicker.ItemsSource = data.ToolDatabases;
            ToolPicker.SelectedItem = data.ToolDatabase;
            filling = false;

            var verifying = data.Findings.Count(f => f.Status == "verifying");
            ForcedCount.Text = data.Findings.Count(f => f.IsForced).ToString("N0");
            ForcedNote.Text = verifying > 0 ? $"{verifying} still being verified" : "all confirmed";
            if (ForcedCount.Text == "0") ForcedNote.Text = "no plans";
            RecommendedCount.Text = data.Findings.Count(f => f.IsRecommended).ToString("N0");
            UndoneCount.Text = data.Findings.Count(f => f.Status == "reverted" || f.Status == "failed").ToString("N0");
            var last = data.Runs.FirstOrDefault();
            LastRunText.Text = last == null ? "never" : last.Started.ToString(last.Started.Date == DateTime.Today ? "HH:mm" : "MMM d");
            LastRunNote.Text = last == null ? "no runs yet" : $"{last.Outcome}, {last.Database}";

            RunGrid.ItemsSource = data.Runs;
            TargetGrid.ItemsSource = data.Targets;
            if (new[] { ShowForced, ShowRecommended, ShowAll, ShowRuns, ShowTargets }.All(b => b.IsChecked != true)) ShowForced.IsChecked = true;
            else ShowView();
        }

        void ShowView()
        {
            if (data == null || !data.Installed) return;
            bool runs = ShowRuns.IsChecked == true, targets = ShowTargets.IsChecked == true;
            RunGrid.Visibility = runs ? Visibility.Visible : Visibility.Collapsed;
            TargetGrid.Visibility = targets ? Visibility.Visible : Visibility.Collapsed;
            FindingPanel.Visibility = runs || targets ? Visibility.Collapsed : Visibility.Visible;
            if (runs || targets) return;

            var selected = (FindingGrid.SelectedItem as Finding)?.Id;
            List<Finding> rows = data.Findings.Where(f => ShowAll.IsChecked == true || (ShowForced.IsChecked == true ? f.IsForced : f.IsRecommended)).ToList();
            FindingGrid.ItemsSource = rows;
            EmptyText.Text = rows.Count > 0 ? "" : ShowForced.IsChecked == true ? "PlanCorrector has no plans forced." : "Nothing here.";
            FindingGrid.SelectedItem = rows.FirstOrDefault(f => f.Id == selected) ?? rows.FirstOrDefault();
            if (rows.Count == 0) ShowDetail(null);
        }

        void ShowDetail(Finding f)
        {
            OpenRegressed.IsEnabled = OpenBetter.IsEnabled = f != null;
            DetailTitle.Text = f == null ? "" : $"Query {f.QueryId} in {f.Database}";
            DetailText.Text = f == null ? "" : f.Note ?? f.Query;
            DetailText.ToolTip = f?.QueryText;
            Chart.Clear(f == null ? "" : "Loading...");
        }

        async void OnFindingSelected(object sender, SelectionChangedEventArgs e)
        {
            var history = ++histories;
            var f = FindingGrid.SelectedItem as Finding;
            ShowDetail(f);
            if (f == null) return;
            try
            {
                var source = server;
                var points = await Task.Run(() => PlanCorrectorData.LoadHistory(source, f));
                if (history == histories) Chart.Show(f, points);
            }
            catch (Exception error) { if (history == histories) Chart.Clear(error.Message); }
        }

        async void OnOpenPlan(object sender, RoutedEventArgs e)
        {
            if (!(FindingGrid.SelectedItem is Finding f)) return;
            try
            {
                var plan = sender == OpenBetter ? f.BetterPlan : f.RegressedPlan;
                var source = server;
                var xml = await Task.Run(() => PlanCorrectorData.LoadPlanXml(source, f.Database, plan));
                if (xml == null) { DetailText.Text = $"Plan {plan} is no longer in Query Store."; return; }
                var folder = Path.Combine(Path.GetTempPath(), "PlanCorrector");
                Directory.CreateDirectory(folder);
                DeleteOldPlans(folder);
                var file = Path.Combine(folder, $"query{f.QueryId}_plan{plan}_{DateTime.Now:HHmmssfff}.sqlplan");
                File.WriteAllText(file, xml, System.Text.Encoding.Unicode);   // the XML declares utf-16
                OpenFile?.Invoke(file);
            }
            catch (Exception error) { DetailText.Text = error.Message; }
        }

        /// <summary>Plan files can hold query text and parameter values, so they don't stay for more than about a day.</summary>
        static void DeleteOldPlans(string folder)
        {
            try
            {
                foreach (var file in new DirectoryInfo(folder).GetFiles("*.sqlplan"))
                {
                    try { if (file.LastWriteTimeUtc < DateTime.UtcNow.AddDays(-1)) file.Delete(); }
                    catch (Exception) { }   // locked: the next opened plan tries again
                }
            }
            catch (Exception) { }   // cleanup must never stop a plan from opening
        }

        async void OnRefresh(object sender, RoutedEventArgs e) => await LoadAsync(data?.ToolDatabase);
        async void OnToolPicked(object sender, SelectionChangedEventArgs e) { if (!filling && ToolPicker.SelectedItem is string name) await LoadAsync(name); }
        void OnView(object sender, RoutedEventArgs e) => ShowView();
        void OnRepoLink(object sender, RoutedEventArgs e) => Process.Start(new ProcessStartInfo(RepoUrl) { UseShellExecute = true });
    }
}
