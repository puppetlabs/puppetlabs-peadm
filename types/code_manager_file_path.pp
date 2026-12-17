# @summary The path of a Code Manager private key or OAuth token file that peadm copies as root
#
# A file under /, with no '..' segment, whose path does not end in '/'. The
# file may live anywhere, so the path is not confined to a directory:
# peadm::migrate downloads it as root from the old primary and uploads,
# chmods and chowns it as root at the same path on the new primary, and
# peadm::util::copy_code_manager_files does the same from the primary to a
# new replica, replacing what is there. No control character, Unicode format
# character or line or paragraph separator either, which would change how the
# messages that name it look. This is the check that
# peadm::get_code_manager_config's safe_path? makes too.
type Peadm::Code_manager_file_path = Pattern[/\A(?!.*\/\.\.(?:\/|\z))\/[^[:cntrl:]\p{Cf}\p{Zl}\p{Zp}]*[^\/[:cntrl:]\p{Cf}\p{Zl}\p{Zp}]\z/]
