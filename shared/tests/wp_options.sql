-- WordPress options with JSON and PHP serialized values, for the screenshot of the Windows app.
use dbf_shop;
drop table if exists wp_options;
create table wp_options (option_id bigint unsigned auto_increment primary key, option_name varchar(191) unique, option_value longtext not null, autoload varchar(20) not null default 'yes');
insert into wp_options (option_name, option_value) values
('siteurl', 'https://example.test'),
('blogname', 'My Shop'),
('active_plugins', 'a:3:{i:0;s:19:"akismet/akismet.php";i:1;s:33:"classic-editor/classic-editor.php";i:2;s:27:"woocommerce/woocommerce.php";}'),
('wp_user_roles', 'a:2:{s:13:"administrator";a:2:{s:4:"name";s:13:"Administrator";s:12:"capabilities";a:3:{s:13:"switch_themes";b:1;s:11:"edit_themes";b:1;s:14:"manage_options";b:1;}}s:6:"editor";a:2:{s:4:"name";s:6:"Editor";s:12:"capabilities";a:2:{s:17:"moderate_comments";b:1;s:10:"edit_pages";b:1;}}}'),
('theme_settings', '{"version": 3, "color": {"palette": ["#fff", "#1e1e1e"]}, "layout": {"contentSize": "720px"}}'),
('posts_per_page', '10'),
('timezone_string', 'Asia/Ho_Chi_Minh'),
('template', 'twentytwentysix');
