using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using PersonalAgent.Core;

namespace PersonalAgent;

sealed partial class MainWindow
{
    readonly ListView sections = new() { DisplayMemberPath = "Title" };
    readonly ComboBox compactSections = new() { DisplayMemberPath = "Title", HorizontalAlignment = HorizontalAlignment.Stretch };
    readonly TextBlock meetingCount = new() { FontSize = 12, Opacity = .72 };
    readonly Button backToLive = new() { HorizontalAlignment = HorizontalAlignment.Stretch };
    readonly StackPanel matches = new() { Orientation = Orientation.Horizontal, Spacing = 8, Visibility = Visibility.Collapsed };
    readonly TextBlock matchCount = new() { VerticalAlignment = VerticalAlignment.Center };
    LibrarySection section = LibrarySection.All;
    List<Meeting> queryResults = [];
    List<Cue> hits = [];
    int hitIndex;
    bool changingList;

    Grid LibraryPane(Grid root)
    {
        var pane = new Grid();
        pane.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        pane.ColumnDefinitions.Add(new() { Width = new GridLength(250) });
        pane.RowDefinitions.Add(new() { Height = GridLength.Auto });
        pane.RowDefinitions.Add(new());
        var navigation = new Grid { RowSpacing = 10 };
        navigation.RowDefinitions.Add(new() { Height = GridLength.Auto });
        navigation.RowDefinitions.Add(new());
        var tools = new StackPanel { Spacing = 10 };
        daily.Click += async (_, _) => await ReportsWindow();
        recall.Click += async (_, _) => await RecallWindow();
        backToLive.Click += (_, _) => { if (active != null) OpenMeeting(active.Id); };
        tools.Children.Add(daily);
        tools.Children.Add(recall);
        tools.Children.Add(backToLive);
        tools.Children.Add(compactSections);
        navigation.Children.Add(tools);
        Grid.SetRow(sections, 1);
        navigation.Children.Add(sections);
        pane.Children.Add(navigation);

        var list = new Grid { RowSpacing = 10 };
        list.RowDefinitions.Add(new() { Height = GridLength.Auto });
        list.RowDefinitions.Add(new() { Height = GridLength.Auto });
        list.RowDefinitions.Add(new());
        list.Children.Add(search);
        Grid.SetRow(meetingCount, 1);
        list.Children.Add(meetingCount);
        Grid.SetRow(meetings, 2);
        meetings.ItemTemplate = (DataTemplate)Application.Current.Resources["MeetingTemplate"];
        list.Children.Add(meetings);
        Grid.SetRow(list, 1);
        Grid.SetColumn(list, 1);
        pane.Children.Add(list);

        void Layout(bool wide)
        {
            Grid.SetColumn(navigation, wide ? 0 : 1);
            Grid.SetRowSpan(navigation, wide ? 2 : 1);
            navigation.Width = wide ? 208 : 250;
            navigation.Margin = wide ? new Thickness(0, 0, 18, 0) : new Thickness(0, 0, 0, 10);
            sections.Visibility = wide ? Visibility.Visible : Visibility.Collapsed;
            compactSections.Visibility = wide ? Visibility.Collapsed : Visibility.Visible;
        }
        Layout(false);
        root.SizeChanged += (_, e) => Layout(e.NewSize.Width >= 1160);
        sections.SelectionChanged += (_, _) => ChooseSection(sections.SelectedItem);
        compactSections.SelectionChanged += (_, _) => ChooseSection(compactSections.SelectedItem);
        meetings.SelectionChanged += (_, _) => { if (!changingList) transcriptTask = SelectMeeting(); };
        search.TextChanged += async (_, _) => await Search();
        var previous = new Button();
        var next = new Button();
        interfaceChanged += () =>
        {
            previous.Content = Ui.T("上一处", "Previous");
            next.Content = Ui.T("下一处", "Next");
        };
        previous.Click += (_, _) => ShowMatch(hitIndex - 1);
        next.Click += (_, _) => ShowMatch(hitIndex + 1);
        matches.Children.Add(matchCount);
        matches.Children.Add(previous);
        matches.Children.Add(next);
        return pane;
    }

    void ChooseSection(object? value)
    {
        if (changingList || value is not LibrarySection selected || selected == section) return;
        section = selected;
        Filter(Selected?.Id);
    }

    async Task Search(bool refresh = false)
    {
        int version = ++searchVersion;
        await Task.Delay(180);
        if (closed || version != searchVersion) return;
        var query = search.Text;
        if (!refresh && query == displayedQuery) return;
        var root = library.Root;
        try
        {
            var items = await Task.Run(() =>
            {
                using var reader = new Library(root, readOnly: true);
                return reader.Meetings(query);
            });
            if (closed || version != searchVersion) return;
            if (refresh && displayedQuery == query &&
                queryResults.Select(m => m.Id).SequenceEqual(items.Select(m => m.Id)))
            {
                UpdateMatches();
                return;
            }
            if (displayedQuery != query) hits = [];
            displayedQuery = query;
            queryResults = items;
            Filter(Selected?.Id);
        }
        catch (Exception ex) { if (!closed && version == searchVersion) status.Text = ex.Message; }
    }

    void OpenMeeting(string id)
    {
        section = LibrarySection.All;
        search.Text = "";
        Load(id);
    }

    void Load(string? id = null)
    {
        searchVersion++;
        var choices = library.Sections();
        section = choices.FirstOrDefault(c => c.Project == section.Project && c.Notes == section.Notes) ?? LibrarySection.All;
        changingList = true;
        sections.ItemsSource = compactSections.ItemsSource = choices;
        changingList = false;
        if (displayedQuery != search.Text) hits = [];
        displayedQuery = search.Text;
        queryResults = library.Meetings(displayedQuery);
        Filter(id ?? Selected?.Id);
    }

    void Filter(string? id)
    {
        var previous = Selected;
        var items = queryResults.Where(section.Includes).ToList();
        changingList = true;
        sections.SelectedItem = compactSections.SelectedItem = section;
        meetings.ItemsSource = items;
        meetings.SelectedItem = items.FirstOrDefault(m => m.Id == id) ?? items.FirstOrDefault();
        changingList = false;
        meetingCount.Text = items.Count == 0 ? Ui.T("没有符合条件的会议", "No matching meetings") : Ui.T($"{items.Count} 场会议", $"Meetings · {items.Count}");
        if (Selected != null) meetings.ScrollIntoView(Selected);
        if (previous == null || previous.Id != Selected?.Id || previous.Finished != Selected.Finished)
            transcriptTask = SelectMeeting();
        else
        {
            UpdateHeader();
            UpdateMatches();
            Refresh();
        }
    }

    void UpdateMatches()
    {
        var previous = hits.Count > 0 ? hits[hitIndex] : null;
        hits = rows.Matches(displayedQuery);
        matches.Visibility = hits.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        if (hits.Count == 0) return;
        hitIndex = hits.FindIndex(c => c.Id == previous?.Id);
        if (hitIndex == -1) ShowMatch(0);
        else
        {
            matchCount.Text = Ui.T($"匹配 {hitIndex + 1} / {hits.Count}", $"Match {hitIndex + 1} of {hits.Count}");
            if (follow.IsChecked == false) transcript.SelectedItem = hits[hitIndex];
        }
    }

    void ShowMatch(int index)
    {
        if (hits.Count == 0) return;
        hitIndex = (index + hits.Count) % hits.Count;
        matchCount.Text = Ui.T($"匹配 {hitIndex + 1} / {hits.Count}", $"Match {hitIndex + 1} of {hits.Count}");
        follow.IsChecked = false;
        transcript.SelectedItem = hits[hitIndex];
        transcript.ScrollIntoView(hits[hitIndex]);
    }
}
