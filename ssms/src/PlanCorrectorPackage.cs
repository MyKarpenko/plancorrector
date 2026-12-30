using System;
using System.ComponentModel.Design;
using System.Data;
using System.Runtime.InteropServices;
using System.Threading;
using Microsoft.SqlServer.Management.Common;
using Microsoft.SqlServer.Management.UI.VSIntegration.ObjectExplorer;
using Microsoft.VisualStudio.PlatformUI;
using Microsoft.VisualStudio.Shell;
using Task = System.Threading.Tasks.Task;

namespace PlanCorrector.Ssms
{
    [PackageRegistration(UseManagedResourcesOnly = true, AllowsBackgroundLoading = true)]
    [InstalledProductRegistration("PlanCorrector for SSMS", "Forced plans and their effect, from Query Store.", "0.1.1")]
    [ProvideMenuResource("Menus.ctmenu", 1)]
    [ProvideToolWindow(typeof(PlanCorrectorWindow), Style = VsDockStyle.MDI)]
    [Guid("c1f7a9e4-3d58-4b26-9e71-6a0d8b52f3c7")]
    public sealed class PlanCorrectorPackage : AsyncPackage
    {
        static readonly Guid CommandSet = new Guid("72e4b0d9-5a13-4c8f-b6e2-1f9c3d7a8046");

        protected override async Task InitializeAsync(CancellationToken token, IProgress<ServiceProgressData> progress)
        {
            await JoinableTaskFactory.SwitchToMainThreadAsync(token);
            if (await GetServiceAsync(typeof(IMenuCommandService)) is OleMenuCommandService menu)
                menu.AddCommand(new MenuCommand((s, e) => JoinableTaskFactory.RunAsync(ShowAsync).FileAndForget("PlanCorrector/Show"),
                    new CommandID(CommandSet, 0x0100)));
        }

        async Task ShowAsync()
        {
            // Always shown for the server selected in Object Explorer at this moment.
            var window = (PlanCorrectorWindow)await ShowToolWindowAsync(typeof(PlanCorrectorWindow), 0, true, DisposalToken);
            await window.View.ReloadAsync();
        }
    }

    [Guid("0a9d3e76-b2c5-4f18-8d47-e5613f9b7c20")]
    public sealed class PlanCorrectorWindow : ToolWindowPane
    {
        internal PlanCorrectorView View { get; }

        public PlanCorrectorWindow() : base(null)
        {
            Caption = "PlanCorrector";
            Content = View = new PlanCorrectorView { SelectServer = SelectedServer, OpenFile = path => VsShellUtilities.OpenDocument(this, path) };
            ApplyTheme(null);
            VSColorTheme.ThemeChanged += ApplyTheme;
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing) VSColorTheme.ThemeChanged -= ApplyTheme;
            base.Dispose(disposing);
        }

        void ApplyTheme(ThemeChangedEventArgs e)
        {
            var c = VSColorTheme.GetThemedColor(EnvironmentColors.ToolWindowBackgroundColorKey);
            View.SetTheme(c.GetBrightness() < 0.5);
        }

        /// <summary>The server that owns the selected Object Explorer node, with the credentials SSMS already has.</summary>
        static ServerSource SelectedServer()
        {
            ThreadHelper.ThrowIfNotOnUIThread();
            if (!(Microsoft.VisualStudio.Shell.Package.GetGlobalService(typeof(IObjectExplorerService)) is IObjectExplorerService explorer)) return null;
            explorer.GetSelectedNodes(out var count, out var nodes);
            if (count == 0 || nodes == null || nodes.Length == 0) return null;
            if (!(nodes[0].Connection is SqlConnectionInfo info)) return null;
            return new ServerSource(info.ServerName, () => (IDbConnection)info.CreateConnectionObject());
        }
    }
}
