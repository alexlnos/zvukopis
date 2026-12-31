mod app;
mod editor;
mod gallery;
mod history;
mod jobs;
mod models;
mod playback;
mod preferences;
mod tools;
mod updates;
mod view;

use adw::prelude::*;
use app::AppState;

fn main() -> gtk::glib::ExitCode {
    if let Some(code) = updates::entry() {
        return if code == 0 {
            gtk::glib::ExitCode::SUCCESS
        } else {
            gtk::glib::ExitCode::FAILURE
        };
    }
    let application = adw::Application::builder()
        .application_id("ru.zvukopis.linux")
        .build();
    application.connect_startup(|_| load_css());
    application.connect_activate(|application| {
        if let Some(window) = application
            .windows()
            .into_iter()
            .find(|window| window.is::<adw::ApplicationWindow>())
        {
            window.present();
            return;
        }
        let state = AppState::new();
        preferences::apply(&preferences::read(&state));
        preferences::metric(&state, "startup", true, None);
        view::present(application, state);
    });
    application.run()
}

fn load_css() {
    let provider = gtk::CssProvider::new();
    provider.load_from_string(include_str!("style.css"));
    gtk::style_context_add_provider_for_display(
        &gtk::gdk::Display::default().expect("display"),
        &provider,
        gtk::STYLE_PROVIDER_PRIORITY_APPLICATION,
    );
}
