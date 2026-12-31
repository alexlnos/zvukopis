use adw::prelude::*;
use gtk::{gdk, gio, glib};
use std::cell::RefCell;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use uuid::Uuid;
use zvuk_core::{Project, Recording, Stage, Storage};

const COVER_CACHE_BYTES: usize = 40 * 1024 * 1024;

/// Lightweight data needed by a visible card. Transcripts remain in the core
/// library and are never cloned just to populate or scroll the gallery.
#[derive(Clone, Debug)]
pub struct CardData {
    pub id: Uuid,
    pub title: String,
    pub project: String,
    pub project_color: i32,
    pub date: String,
    pub duration: Option<f64>,
    pub favorite: bool,
    pub video: bool,
    pub hit: Option<String>,
    pub status: Option<String>,
    poster: Option<Poster>,
}
impl CardData {
    pub fn new(
        record: &Recording,
        project: Option<&Project>,
        storage: &Storage,
        calendar: &Calendar,
    ) -> Self {
        let media = record.media.as_ref();
        let poster = media.and_then(|media| {
            if !media.video {
                return None;
            }
            let path = storage.copy(record)?;
            path.is_file().then(|| Poster {
                key: format!("video:{}", media.copy_digest),
                source: CoverSource::Video {
                    path,
                    seconds: (media.duration * 0.1).clamp(0.0, 2.0),
                },
            })
        });
        Self {
            id: record.id,
            title: record.title.clone(),
            project: project
                .map_or(crate::preferences::tr("Без проекта"), |p| {
                    p.name.as_str()
                })
                .to_owned(),
            project_color: project.map_or(-1, |p| p.color),
            date: calendar.date_label(record.file_created.unwrap_or(record.created)),
            duration: media.map(|media| media.duration),
            favorite: record.favorite == Some(true),
            video: media.is_some_and(|media| media.video),
            hit: None,
            status: match record.status {
                Stage::Ready => None,
                Stage::Draft => Some(crate::preferences::tr("Черновик").into()),
                Stage::Queued => Some(crate::preferences::tr("В очереди").into()),
                Stage::Preparing
                | Stage::Encoding
                | Stage::Verifying
                | Stage::Voices
                | Stage::Transcribing => Some(crate::preferences::tr("Обработка…").into()),
                Stage::Failed => Some(crate::preferences::tr("Ошибка").into()),
                Stage::Cancelled => Some(crate::preferences::tr("Отменено").into()),
            },
            poster,
        }
    }
    fn poster(&self) -> Poster {
        self.poster.clone().unwrap_or_else(|| Poster {
            key: format!("cover:{}", self.id.as_bytes()[0] % 3),
            source: CoverSource::Resource(self.id.as_bytes()[0] as usize % 3),
        })
    }
}

#[derive(Clone, Debug)]
struct Poster {
    key: String,
    source: CoverSource,
}
#[derive(Clone, Debug)]
enum CoverSource {
    Resource(usize),
    Video { path: PathBuf, seconds: f64 },
}
struct CachedCover {
    texture: gdk::Texture,
    cost: usize,
}
#[derive(Default)]
struct CoverCache {
    entries: HashMap<String, CachedCover>,
    generations: HashMap<usize, u64>,
    bytes: usize,
}
impl CoverCache {
    fn insert(&mut self, key: String, texture: gdk::Texture) {
        let cost = texture.width().max(0) as usize * texture.height().max(0) as usize * 4;
        if let Some(old) = self.entries.remove(&key) {
            self.bytes = self.bytes.saturating_sub(old.cost);
        }
        // A bounded cache is preferable to retaining every decoded full-size
        // frame. Eviction order is intentionally unspecified.
        while self.bytes + cost > COVER_CACHE_BYTES {
            let Some(oldest) = self.entries.keys().next().cloned() else {
                break;
            };
            if let Some(old) = self.entries.remove(&oldest) {
                self.bytes = self.bytes.saturating_sub(old.cost);
            }
        }
        if cost <= COVER_CACHE_BYTES {
            self.bytes += cost;
            self.entries.insert(key, CachedCover { texture, cost });
        }
    }
}

type BoundStatus = Rc<RefCell<HashMap<usize, (Uuid, glib::WeakRef<gtk::Label>)>>>;
type MenuHandler = Rc<RefCell<Box<dyn Fn(Uuid, &gtk::MenuButton)>>>;
type FavoriteHandler = Rc<RefCell<Box<dyn Fn(Uuid)>>>;

pub struct Gallery {
    pub root: gtk::ScrolledWindow,
    pub selection: gtk::SingleSelection,
    grid: gtk::GridView,
    list: gtk::ListView,
    model: gio::ListStore,
    records: Rc<RefCell<HashMap<Uuid, CardData>>>,
    favorite_handler: FavoriteHandler,
    menu_handler: MenuHandler,
    statuses: BoundStatus,
}
impl Gallery {
    pub fn new(resources: &Path, on_select: impl Fn(Uuid) + 'static) -> Rc<Self> {
        let model = gio::ListStore::new::<glib::BoxedAnyObject>();
        let selection = gtk::SingleSelection::new(Some(model.clone()));
        selection.set_autoselect(false);
        selection.set_can_unselect(true);
        let records = Rc::new(RefCell::new(HashMap::<Uuid, CardData>::new()));
        let cache = Rc::new(RefCell::new(CoverCache::default()));
        let favorite_handler = Rc::new(RefCell::new(Box::new(|_| {}) as Box<dyn Fn(Uuid)>));
        let menu_handler: MenuHandler = Rc::new(RefCell::new(Box::new(|_, _| {})));
        let statuses: BoundStatus = Rc::default();
        let make_factory = |compact: bool| {
            let factory = gtk::SignalListItemFactory::new();
            factory.connect_setup({
                let favorite_handler = favorite_handler.clone();
                move |_, item| {
                    item.downcast_ref::<gtk::ListItem>()
                        .unwrap()
                        .set_child(Some(&card(favorite_handler.clone(), compact)));
                }
            });
            factory.connect_bind({
                let statuses = statuses.clone();
                let menu_handler = menu_handler.clone();
                let records = records.clone();
                let cache = cache.clone();
                let resources = resources.to_path_buf();
                move |_, item| {
                    let item = item.downcast_ref::<gtk::ListItem>().unwrap();
                    let Some(id) = item
                        .item()
                        .and_downcast::<glib::BoxedAnyObject>()
                        .map(|object| *object.borrow::<Uuid>())
                    else {
                        return;
                    };
                    let Some(record) = records.borrow().get(&id).cloned() else {
                        return;
                    };
                    let row = item.child().and_downcast::<gtk::Box>().unwrap();
                    let picture = find_named(row.upcast_ref(), "cover")
                        .and_downcast::<gtk::Picture>()
                        .unwrap();
                    let menu = find_named(row.upcast_ref(), "record-menu")
                        .and_downcast::<gtk::MenuButton>()
                        .unwrap();
                    // Rows are recycled. Always use the ID of the current binding.
                    menu.set_popover(None::<&gtk::Popover>);
                    let handler = menu_handler.clone();
                    menu.set_create_popup_func(move |button| handler.borrow()(id, button));
                    bind_cover(&picture, record.poster(), &resources, cache.clone());
                    find_named(row.upcast_ref(), "title")
                        .and_downcast::<gtk::Label>()
                        .unwrap()
                        .set_label(&record.title);
                    find_named(row.upcast_ref(), "project")
                        .and_downcast::<gtk::Label>()
                        .unwrap()
                        .set_label(&record.project);
                    let dot = find_named(row.upcast_ref(), "project-dot")
                        .and_downcast::<gtk::Label>()
                        .unwrap();
                    for index in 0..8 {
                        dot.remove_css_class(&format!("project-{index}"));
                    }
                    dot.remove_css_class("project-none");
                    let project_class = if record.project_color < 0 {
                        "project-none".to_owned()
                    } else {
                        format!("project-{}", record.project_color as usize % 8)
                    };
                    dot.add_css_class(&project_class);
                    find_named(row.upcast_ref(), "date")
                        .and_downcast::<gtk::Label>()
                        .unwrap()
                        .set_label(&record.date);
                    let status = find_named(row.upcast_ref(), "status")
                        .and_downcast::<gtk::Label>()
                        .unwrap();
                    statuses
                        .borrow_mut()
                        .insert(status.as_ptr() as usize, (id, status.downgrade()));
                    let hit = find_named(row.upcast_ref(), "match-text")
                        .and_downcast::<gtk::Label>()
                        .unwrap();
                    hit.set_label(record.hit.as_deref().unwrap_or(""));
                    hit.set_tooltip_text(record.hit.as_deref());
                    hit.set_visible(record.hit.is_some());
                    status.set_label(record.status.as_deref().unwrap_or(""));
                    status.set_visible(record.status.is_some());
                    let duration = find_named(row.upcast_ref(), "duration")
                        .and_downcast::<gtk::Label>()
                        .unwrap();
                    duration.set_label(&record.duration.map_or(String::new(), |duration| {
                        zvuk_core::export::clock(duration, false)
                    }));
                    duration.set_visible(record.duration.is_some());
                    find_named(row.upcast_ref(), "media-kind")
                        .and_downcast::<gtk::Image>()
                        .unwrap()
                        .set_icon_name(Some(if record.video {
                            "video-x-generic-symbolic"
                        } else {
                            "audio-x-generic-symbolic"
                        }));
                    let favorite = find_named(row.upcast_ref(), "favorite")
                        .and_downcast::<gtk::Button>()
                        .unwrap();
                    favorite.set_icon_name(if record.favorite {
                        "starred-symbolic"
                    } else {
                        "non-starred-symbolic"
                    });
                    favorite.remove_css_class("is-favorite");
                    if record.favorite {
                        favorite.add_css_class("is-favorite");
                    }
                    favorite.set_action_target_value(Some(&id.to_string().to_variant()));
                }
            });
            factory.connect_unbind(|_, item| {
                let item = item.downcast_ref::<gtk::ListItem>().unwrap();
                let Some(row) = item.child().and_downcast::<gtk::Box>() else {
                    return;
                };
                if let Some(picture) =
                    find_named(row.upcast_ref(), "cover").and_downcast::<gtk::Picture>()
                {
                    picture.set_paintable(None::<&gdk::Paintable>);
                }
            });
            factory
        };
        let grid = gtk::GridView::new(Some(selection.clone()), Some(make_factory(false)));
        let list = gtk::ListView::new(None::<gtk::SingleSelection>, Some(make_factory(true)));
        list.set_show_separators(true);
        list.add_css_class("library-list");
        grid.set_min_columns(1);
        grid.set_max_columns(5);
        grid.add_css_class("library-grid");
        let root = gtk::ScrolledWindow::builder()
            .child(&grid)
            .vexpand(true)
            .hexpand(true)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .build();
        let gallery = Rc::new(Self {
            root,
            grid,
            list,
            selection,
            model,
            records,
            favorite_handler,
            menu_handler,
            statuses,
        });
        gallery
            .selection
            .connect_selection_changed(move |selection, _, _| {
                if let Some(id) = selection
                    .selected_item()
                    .and_downcast::<glib::BoxedAnyObject>()
                    .map(|object| *object.borrow::<Uuid>())
                {
                    on_select(id);
                }
            });
        gallery
    }
    pub fn show_list(&self, enabled: bool) {
        if enabled {
            self.grid.set_model(None::<&gtk::SingleSelection>);
            self.root.set_child(Some(&self.list));
            self.list.set_model(Some(&self.selection));
        } else {
            self.list.set_model(None::<&gtk::SingleSelection>);
            self.root.set_child(Some(&self.grid));
            self.grid.set_model(Some(&self.selection));
        }
    }
    pub fn visible_ids(&self) -> Vec<Uuid> {
        (0..self.model.n_items())
            .filter_map(|i| {
                self.model
                    .item(i)
                    .and_downcast::<glib::BoxedAnyObject>()
                    .map(|o| *o.borrow::<Uuid>())
            })
            .collect()
    }

    pub fn set_progress(&self, id: Uuid, progress: &str) {
        let mut records = self.records.borrow_mut();
        let Some(record) = records.get_mut(&id) else {
            return;
        };
        if record.status.as_deref() == Some(progress) {
            return;
        }
        record.status = Some(progress.to_string());
        drop(records);
        self.statuses.borrow_mut().retain(|_, (item, weak)| {
            let Some(label) = weak.upgrade() else {
                return false;
            };
            if *item == id {
                label.set_label(progress);
                label.set_visible(true);
            }
            true
        });
    }

    pub fn replace(&self, records: Vec<CardData>) {
        self.selection.unselect_all();
        self.model.remove_all();
        // Appending can synchronously bind a visible ListItem. Every record
        // must therefore be available before the first model notification.
        let ids = records.iter().map(|record| record.id).collect::<Vec<_>>();
        *self.records.borrow_mut() = records
            .into_iter()
            .map(|record| (record.id, record))
            .collect();
        self.model.extend_from_slice(
            &ids.into_iter()
                .map(glib::BoxedAnyObject::new)
                .collect::<Vec<_>>(),
        );
    }
    pub fn is_empty(&self) -> bool {
        self.model.n_items() == 0
    }
    pub fn item_count(&self) -> u32 {
        self.model.n_items()
    }
    pub fn set_menu_handler(&self, handler: impl Fn(Uuid, &gtk::MenuButton) + 'static) {
        *self.menu_handler.borrow_mut() = Box::new(handler);
    }
    pub fn set_favorite_handler(&self, handler: impl Fn(Uuid) + 'static) {
        *self.favorite_handler.borrow_mut() = Box::new(handler);
    }
}

fn card(favorite_handler: FavoriteHandler, compact: bool) -> gtk::Box {
    let container = if compact {
        gtk::Box::new(gtk::Orientation::Horizontal, 16)
    } else {
        gtk::Box::new(gtk::Orientation::Vertical, 6)
    };
    if compact {
        container.add_css_class("recording-line");
    } else {
        container.add_css_class("recording-card");
        container.set_margin_bottom(23);
    }
    let (w, h) = if compact { (82, 52) } else { (245, 142) };
    container.set_margin_start(10);
    container.set_margin_end(10);
    container.set_hexpand(true);
    let cover = gtk::Picture::new();
    cover.set_widget_name("cover");
    cover.set_size_request(w, h);
    cover.set_hexpand(!compact);
    cover.set_can_shrink(true);
    cover.set_content_fit(gtk::ContentFit::Cover);
    cover.add_css_class("recording-cover");
    let kind = gtk::Image::from_icon_name("audio-x-generic-symbolic");
    kind.set_widget_name("media-kind");
    kind.set_pixel_size(14);
    kind.add_css_class("media-kind");
    let duration = gtk::Label::new(None);
    duration.set_width_chars(5);
    duration.set_widget_name("duration");
    duration.add_css_class("duration");
    let favorite = gtk::Button::from_icon_name("non-starred-symbolic");
    favorite.set_widget_name("favorite");
    favorite.add_css_class("favorite");
    favorite.set_tooltip_text(Some("Избранное"));
    favorite.connect_clicked(move |button| {
        if let Some(id) = button
            .action_target_value()
            .and_then(|value| value.str().map(str::to_owned))
            .and_then(|id| Uuid::parse_str(&id).ok())
        {
            favorite_handler.borrow()(id);
        }
    });
    favorite.set_valign(gtk::Align::Start);
    favorite.set_halign(gtk::Align::End);
    favorite.set_margin_top(8);
    favorite.set_margin_end(8);
    let overlay = gtk::Overlay::new();
    overlay.add_css_class("cover-frame");
    let area = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    area.set_size_request(w, h);
    overlay.set_child(Some(&area));
    overlay.add_overlay(&cover);
    kind.set_halign(gtk::Align::Start);
    kind.set_valign(gtk::Align::Start);
    kind.set_margin_top(11);
    kind.set_margin_start(11);
    duration.set_halign(gtk::Align::End);
    duration.set_valign(gtk::Align::End);
    duration.set_margin_bottom(11);
    duration.set_margin_end(11);
    overlay.add_overlay(&kind);
    overlay.add_overlay(&favorite);
    if !compact {
        overlay.add_overlay(&duration);
    }
    overlay.set_hexpand(!compact);
    overlay.set_size_request(w, h);
    overlay.set_overflow(gtk::Overflow::Hidden);
    container.append(&overlay);
    let title = label("title", "recording-title");
    title.set_hexpand(true);
    title.set_max_width_chars(26);
    title.set_lines(if compact { 1 } else { 2 });
    title.set_wrap(!compact);
    title.set_wrap_mode(gtk::pango::WrapMode::WordChar);
    title.set_valign(gtk::Align::Start);
    let labels = if compact {
        let labels = gtk::Box::new(gtk::Orientation::Vertical, 5);
        labels.set_hexpand(true);
        labels.set_valign(gtk::Align::Center);
        container.append(&labels);
        labels
    } else {
        container.clone()
    };
    let menu = gtk::MenuButton::builder()
        .icon_name("view-more-symbolic")
        .tooltip_text(crate::preferences::tr("Действия с записью"))
        .valign(gtk::Align::Start)
        .build();
    menu.set_widget_name("record-menu");
    menu.add_css_class("flat");
    menu.add_css_class("card-actions");
    context_click(&container, &menu);
    if compact {
        labels.append(&title);
    } else {
        let top = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        top.append(&title);
        top.append(&menu);
        labels.append(&top);
    }
    let meta = gtk::Box::new(gtk::Orientation::Horizontal, 5);
    meta.set_hexpand(true);
    let dot = gtk::Label::new(Some("●"));
    dot.set_widget_name("project-dot");
    let project = label("project", "card-meta");
    project.set_max_width_chars(20);
    let separator = gtk::Label::new(Some("·"));
    let date = label("date", "card-meta");
    date.set_hexpand(false);
    date.set_max_width_chars(22);
    meta.append(&dot);
    meta.append(&project);
    meta.append(&separator);
    meta.append(&date);
    labels.append(&meta);
    let hit = label("match-text", "accent");
    hit.set_ellipsize(gtk::pango::EllipsizeMode::End);
    hit.set_max_width_chars(if compact { 76 } else { 28 });
    hit.set_visible(false);
    labels.append(&hit);
    let status = label("status", "status-label");
    status.set_visible(false);
    container.append(&status);
    if compact {
        overlay.remove_overlay(&favorite);
        overlay.remove_overlay(&kind);
        kind.set_margin_top(0);
        kind.set_margin_start(0);
        kind.set_valign(gtk::Align::Center);
        kind.remove_css_class("media-kind");
        favorite.set_valign(gtk::Align::Center);
        favorite.set_margin_top(0);
        favorite.remove_css_class("favorite");
        favorite.add_css_class("flat");
        duration.set_valign(gtk::Align::Center);
        duration.set_margin_bottom(0);
        duration.remove_css_class("duration");
        duration.add_css_class("numeric");
        container.append(&kind);
        container.append(&duration);
        container.append(&favorite);
        menu.set_valign(gtk::Align::Center);
        container.append(&menu);
    }
    container
}

pub fn context_click(owner: &impl IsA<gtk::Widget>, button: &gtk::MenuButton) {
    let click = gtk::GestureClick::new();
    click.set_button(3);
    click.set_propagation_phase(gtk::PropagationPhase::Capture);
    let weak = button.downgrade();
    click.connect_pressed(move |gesture, _, _, _| {
        gesture.set_state(gtk::EventSequenceState::Claimed);
        if let Some(menu) = weak.upgrade() {
            menu.popup();
        }
    });
    owner.add_controller(click);
}

fn bind_cover(
    picture: &gtk::Picture,
    poster: Poster,
    resources: &Path,
    cache: Rc<RefCell<CoverCache>>,
) {
    let picture_id = picture.as_ptr() as usize;
    let expected = {
        let mut cache = cache.borrow_mut();
        let next = cache
            .generations
            .get(&picture_id)
            .copied()
            .unwrap_or(0)
            .wrapping_add(1);
        cache.generations.insert(picture_id, next);
        next
    };
    if let Some(hit) = cache.borrow().entries.get(&poster.key) {
        picture.set_paintable(Some(&hit.texture));
        return;
    }
    picture.set_paintable(None::<&gdk::Paintable>);
    let weak = picture.downgrade();
    match poster.source {
        CoverSource::Resource(index) => {
            let file = gio::File::for_path(resources.join(format!("Cover-{index}.jpg")));
            file.load_contents_async(None::<&gio::Cancellable>, move |result| match result {
                Ok((bytes, _)) => apply_cover(
                    &weak,
                    &cache,
                    poster.key,
                    picture_id,
                    expected,
                    glib::Bytes::from_owned(bytes),
                ),
                Err(error) => eprintln!(
                    "cover read failed: domain {:?}, code {}",
                    error.domain(),
                    error.code()
                ),
            });
        }
        CoverSource::Video { path, seconds } => {
            let seconds = format!("{seconds:.3}");
            let arguments = [
                std::ffi::OsStr::new("ffmpeg"),
                std::ffi::OsStr::new("-v"),
                std::ffi::OsStr::new("error"),
                std::ffi::OsStr::new("-nostdin"),
                std::ffi::OsStr::new("-protocol_whitelist"),
                std::ffi::OsStr::new("file,pipe"),
                std::ffi::OsStr::new("-i"),
                path.as_os_str(),
                std::ffi::OsStr::new("-map"),
                std::ffi::OsStr::new("0:v:0"),
                std::ffi::OsStr::new("-ss"),
                std::ffi::OsStr::new(seconds.as_str()),
                std::ffi::OsStr::new("-frames:v"),
                std::ffi::OsStr::new("1"),
                std::ffi::OsStr::new("-vf"),
                std::ffi::OsStr::new("scale=800:-2"),
                std::ffi::OsStr::new("-f"),
                std::ffi::OsStr::new("image2pipe"),
                std::ffi::OsStr::new("-vcodec"),
                std::ffi::OsStr::new("mjpeg"),
                std::ffi::OsStr::new("pipe:1"),
            ];
            let Ok(process) = gio::Subprocess::newv(
                &arguments,
                gio::SubprocessFlags::STDOUT_PIPE | gio::SubprocessFlags::STDERR_SILENCE,
            ) else {
                return;
            };
            let completion = process.clone();
            process.communicate_async(None, None::<&gio::Cancellable>, move |result| {
                if completion.is_successful()
                    && let Ok((Some(bytes), _)) = result
                {
                    apply_cover(&weak, &cache, poster.key, picture_id, expected, bytes);
                }
            });
        }
    }
}

fn apply_cover(
    weak: &glib::WeakRef<gtk::Picture>,
    cache: &Rc<RefCell<CoverCache>>,
    key: String,
    picture_id: usize,
    expected: u64,
    bytes: glib::Bytes,
) {
    let Some(picture) = weak.upgrade() else {
        return;
    };
    if cache.borrow().generations.get(&picture_id) != Some(&expected) {
        return;
    }
    match gdk::Texture::from_bytes(&bytes) {
        Ok(texture) => {
            picture.set_paintable(Some(&texture));
            cache.borrow_mut().insert(key, texture);
        }
        Err(error) => eprintln!(
            "cover decode failed: domain {:?}, code {}",
            error.domain(),
            error.code()
        ),
    }
}

fn label(name: &str, class: &str) -> gtk::Label {
    let label = gtk::Label::new(None);
    label.set_widget_name(name);
    label.set_xalign(0.0);
    label.set_ellipsize(gtk::pango::EllipsizeMode::End);
    label.add_css_class(class);
    label
}

fn find_named(root: &gtk::Widget, name: &str) -> Option<gtk::Widget> {
    if root.widget_name() == name {
        return Some(root.clone());
    }
    let mut child = root.first_child();
    while let Some(widget) = child {
        if let Some(found) = find_named(&widget, name) {
            return Some(found);
        }
        child = widget.next_sibling();
    }
    None
}

/// Core timestamps are Unix seconds; the Apple reference epoch is applied only
/// by Library.json serialization in the shared storage layer.
// Share the same local day across every card in one refresh, even across midnight.
pub struct Calendar {
    today: Option<(i32, i32)>,
    yesterday: Option<(i32, i32)>,
}

impl Calendar {
    pub fn now() -> Self {
        let date = glib::DateTime::now_local().ok();
        let key = |d: &glib::DateTime| (d.year(), d.day_of_year());
        Self {
            today: date.as_ref().map(key),
            yesterday: date.and_then(|d| d.add_days(-1).ok()).as_ref().map(key),
        }
    }

    fn date_label(&self, unix_seconds: f64) -> String {
        let Ok(date) = glib::DateTime::from_unix_local(unix_seconds.round() as i64) else {
            return String::new();
        };
        let day_key = Some((date.year(), date.day_of_year()));
        let day = if day_key == self.today {
            crate::preferences::tr("сегодня").to_owned()
        } else if day_key == self.yesterday {
            crate::preferences::tr("вчера").to_owned()
        } else if crate::preferences::english() {
            let month = [
                "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
            ][date.month() as usize - 1];
            if Some(date.year()) == self.today.map(|d| d.0) {
                format!("{month} {}", date.day_of_month())
            } else {
                format!("{month} {}, {}", date.day_of_month(), date.year())
            }
        } else {
            let month = match date.month() {
                1 => "января",
                2 => "февраля",
                3 => "марта",
                4 => "апреля",
                5 => "мая",
                6 => "июня",
                7 => "июля",
                8 => "августа",
                9 => "сентября",
                10 => "октября",
                11 => "ноября",
                _ => "декабря",
            };
            if Some(date.year()) == self.today.map(|d| d.0) {
                format!("{} {month}", date.day_of_month())
            } else {
                format!("{} {month} {}", date.day_of_month(), date.year())
            }
        };
        format!("{day}, {:02}:{:02}", date.hour(), date.minute())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cards_do_not_require_managed_media() {
        let dir = tempfile::tempdir().unwrap();
        let record = Recording::new("synthetic.m4a".into());
        let card = CardData::new(&record, None, &Storage::new(dir.path()), &Calendar::now());
        assert_eq!(card.project, "Без проекта");
        assert!(card.poster.is_none());
        assert!(card.duration.is_none());
    }
}
