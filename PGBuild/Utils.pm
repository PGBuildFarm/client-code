
package PGBuild::Utils;

=comment

Copyright (c) 2003-2024, Andrew Dunstan

See accompanying License file for license details

=cut

# utility routines for the buildfarm

use strict;
use warnings;

use Carp;
use Config;
use Fcntl qw(:seek);
use File::Basename;
use File::Find qw();
use File::Path 'mkpath';
use File::Copy;
use File::Temp qw(tempfile);
use File::Spec;
use POSIX ();

our ($VERSION); $VERSION = 'REL_22';

## no critic (ProhibitAutomaticExportation)
use Exporter qw(import);
our (@EXPORT, @EXPORT_OK, %EXPORT_TAGS);
@EXPORT = qw(run_log time_str process_module_hooks register_module_hooks
  get_stack_trace cleanlogs writelog written_log_file
  set_last find_last step_wanted send_result
  file_lines file_contents check_make_log_warnings
  find_in_path $log_file_marker set_last_stage get_last_stage
  check_install_is_complete spawn save_install copydir
  rmtree normalize_locales locale_is_utf8 osname
);
%EXPORT_TAGS = qw();
@EXPORT_OK = qw($st_prefix $logdirname $branch_root $steps_completed
  %skip_steps %only_steps $tmpdir $devnull $send_result_routine $ts_prefix
  baseline_meson_options
);

# Configure a private baseline installation like the animal's Meson build.
# Keep explicitly quoted config fragments, as in run_build.pl.
sub baseline_meson_options
{
	my ($opts, $installdir) = @_;
	my @opts = map { /['"]/ ? $_ : "'$_'" } @$opts;
	return join(' ', '-Dauto_features=disabled', @opts, '-Dlibdir=lib',
		qq{-Dprefix="$installdir"});
}

my %module_hooks;

# the file name and lines of the log last written by writelog()
my ($last_log_file, $last_log_lines);

our (
	$core_file_glob, $st_prefix, $logdirname, $branch_root,
	$steps_completed, %skip_steps, %only_steps, $tmpdir,
	$send_result_routine, $devnull, $log_file_marker, $ts_prefix,
);

my $saved;    # have we already saved the binaries

# cached result of osname()
my $osname;

BEGIN
{
	$log_file_marker = "==~_~===-=-===~_~==";
	$ts_prefix = "";
	$devnull = File::Spec->devnull;
}

# The OS name to use for platform checks, in place of $^O/$Config{osname}.
# MSYS2's perl used to report "msys", but recent releases report "cygwin",
# just like a real Cygwin perl. Map that back to "msys", telling the two
# apart by the kernel name, which only Cygwin reports as CYGWIN_NT-*.
# MSYS2 reports MSYS_NT-*, MINGW64_NT-* and so on.
sub osname
{
	return $osname if defined $osname;
	$osname = $Config{osname};
	$osname = 'msys'
	  if $osname eq 'cygwin' && (POSIX::uname())[0] !~ /^CYGWIN/;
	return $osname;
}

# wrap the main program's send_res routine (formerly send_result)
sub send_result
{
	# shouldn't return, but keep perlcritic happy.
	return &$send_result_routine(@_);
}

# something like IPC::RUN but without requiring it, as some installations
# lack it.

# $filedir is optional. Omitted, the location is inferred from the
# buildfarm run's globals, which is what every in-tree caller wants.
# Passing it explicitly lets code that runs outside a buildfarm run --
# check_patch_stack.pl, via PGBuild::PatchSeries -- use run_log at all:
# $branch_root, $st_prefix and $logdirname are set by run_build.pl and
# are undef otherwise, so the inferred path would collapse to "/".
sub run_log
{
	my $command = shift;
	my $filedir = shift || "$branch_root/$st_prefix$logdirname";
	mkpath($filedir);
	my $file = "$filedir/lastcommand.log";
	my $stfile = "$filedir/laststatus";
	unlink $file;
	unlink $stfile;

	if ($Config{osname} eq 'MSWin32')
	{
		# can't use more robust Unix shell syntax with DOS shell
		system("$command >$file 2>&1");
	}
	else
	{
		my $ucmd = "{ $command; echo \$? > $stfile; }";
		my $getstat = "read st < $stfile; exit \$st";

		if ($ENV{BF_LOG_TIME} && -x "/usr/bin/ts")
		{
			# this somewhat convoluted syntax ensures $? will be the exit
			# status of the command
			system("$ucmd 2>&1 | /usr/bin/ts > $file; $getstat");
		}
		else
		{
			# not actually necessary in this case but done this way
			# for uniformity
			system("$ucmd > $file 2>&1; $getstat");
		}
	}
	unlink $stfile;
	my @loglines;
	if (-e $file)
	{
		# shouldn't fail, but I've seen it, so die if it does
		open(my $handle, '<', $file) || die "opening $file for $command: $!";
		@loglines = <$handle>;
		close $handle;

		# the idea is if we're interrupted the file will still be there
		# but if we get here the command has run to completion and we can
		# just return the rows and remove the file.
		# in theory there's a small race condition here
		unlink $file;
	}
	return wantarray ? @loglines : "@loglines";
}

sub time_str
{
	my ($sec, $min, $hour, $mday, $mon, $year, $wday, $yday, $isdst) =
	  localtime(time);
	return sprintf("%s[%.2d:%.2d:%.2d] ", $ts_prefix, $hour, $min, $sec);
}

sub register_module_hooks
{
	my $who = shift;
	my $what = shift;
	while (my ($hook, $func) = each %$what)
	{
		$module_hooks{$hook} ||= [];
		push(@{ $module_hooks{$hook} }, [ $func, $who ]);
	}
	return;
}

sub process_module_hooks
{
	my $hook = shift;

	# pass remaining args (if any) to module func
	foreach my $module (@{ $module_hooks{$hook} })
	{
		my ($func, $module_instance) = @$module;
		&$func($module_instance, @_);
	}
	return;
}

sub get_stack_trace_cygwin
{
	my $bindir = shift;
	my $pgdata = shift;

	my @cores;

	if (-e "$pgdata/postgresql.conf")
	{
		@cores = glob("$pgdata/*.stackdump");
	}
	else
	{
		# if this isn't a data directory, go hunting for subdirectories
		# that are data directories and then look in those for core files
		my @datadirs;
		my $wanted =
		  sub { $_ eq 'postgresql.conf' && push @datadirs, $File::Find::dir; };
		File::Find::find($wanted, $pgdata);
		foreach my $dir (@datadirs)
		{
			push(@cores, glob("$dir/*.stackdump"));
		}
	}

	# no core = no result
	return () unless @cores;

	my @trace = ("\n\n");

	foreach my $stacktrace (@cores)
	{
		my @lines = file_lines($stacktrace);
		my @addrs;
		foreach my $line (@lines)
		{
			next unless $line =~ /^[[:xdigit:]]+\s+([[:xdigit:]]+)\s/;
			push(@addrs, "$1\n");
		}
		my ($addrfile, $addrfilename) = tempfile("stackaddrXXXX");
		print $addrfile @addrs;
		close $addrfile;
		my @tracelines = `addr2line -f -e $bindir/postgres.exe < $addrfilename`;
		do { s!.*/src/!src/!; }
		  foreach @tracelines;
		push @trace,
		  "$log_file_marker stack trace: $stacktrace $log_file_marker\n",
		  @lines, "\n---- backtrace ----\n", @tracelines;
	}

	return @trace;
}

sub get_stack_trace
{
	return get_stack_trace_cygwin(@_) if ($ENV{CYGWIN});

	my $bindir = shift;
	my $pgdata = shift;

	return () unless -d $pgdata;

	my @cores;

	if (-e "$pgdata/postgresql.conf")
	{
		@cores = glob("$pgdata/$core_file_glob");
	}
	else
	{
		# if this isn't a data directory, go hunting for subdirectories
		# that are data directories and then look in those for core files
		my @datadirs;
		my $wanted =
		  sub { $_ eq 'postgresql.conf' && push @datadirs, $File::Find::dir; };
		File::Find::find($wanted, $pgdata);
		foreach my $dir (@datadirs)
		{
			push(@cores, glob("$dir/$core_file_glob"));
		}
	}

	# no core = no result
	return () unless @cores;

	# no gdb = no result
	system "gdb --version > $devnull 2>&1";
	my $status = $? >> 8;
	return () if $status;

	my $cmdfile = "./gdbcmd";
	my $handle;
	open($handle, '>', $cmdfile) || die "opening $cmdfile: $!";
	print $handle "bt\n";
	print $handle 'p $_siginfo', "\n";
	close($handle);

	my @trace = ("\n\n");

	foreach my $core (@cores)
	{
		my @onetrace =
		  run_log("gdb -x $cmdfile --batch $bindir/postgres $core");
		push(@trace,
			"$log_file_marker stack trace: $core $log_file_marker\n",
			@onetrace);
	}

	unlink $cmdfile;

	return @trace;
}

sub cleanlogs
{
	my $lrname = $st_prefix . $logdirname;
	rmtree("$lrname");
	mkdir "$lrname" || die "can't make $lrname dir: $!";
	return;
}

sub writelog
{
	my $stage = shift;
	my $fname = "$stage.log";
	my $loglines = shift;
	my $handle;
	my $lrname = $st_prefix . $logdirname;
	open($handle, '>', "$lrname/$fname") || die "opening $lrname/$fname: $!";
	print $handle @$loglines;
	close($handle);
	($last_log_file, $last_log_lines) = ($fname, $loglines);
	return;
}

# if $loglines is the log last written by writelog(), return its file name
sub written_log_file
{
	my $loglines = shift;
	return unless $last_log_lines && $loglines == $last_log_lines;
	return $last_log_file;
}

sub check_make_log_warnings
{
	my $stage = shift;
	my $verbose = shift;
	my $fname = "$stage.log";
	my $lrname = $st_prefix . $logdirname;
	my @lines = grep { /(?<!-)warning/i } file_lines("$lrname/$fname");
	print "Found warnings:\n", @lines if $verbose && @lines;
	return scalar(@lines);
}

# get a file as a list of lines

sub file_lines
{
	my $filename = shift;
	my $filepos = shift;
	my $handle;
	open($handle, '<', $filename) || croak "opening $filename: $!";
	seek($handle, $filepos, SEEK_SET) if $filepos;
	my @lines = <$handle>;
	close $handle;
	return @lines;
}

# get a file as a single string

sub file_contents
{
	my $filename = shift;
	my $filepos = shift;
	my $handle;
	open($handle, '<', $filename) || croak "opening $filename: $!";
	seek($handle, $filepos, SEEK_SET) if $filepos;
	local $/ = undef;
	my $contents = <$handle>;
	close $handle;
	return $contents;
}

sub find_last
{
	my $which = shift;
	my $stname = $st_prefix . "last.$which";
	my $handle;
	open($handle, '<', $stname) or return;
	my $time = <$handle>;
	close($handle);
	chomp $time;
	return $time + 0;
}

sub set_last
{
	my $which = shift;
	my $stname = $st_prefix . "last.$which";
	my $st_now = shift || time;
	my $handle;
	open($handle, '>', $stname) or die "opening $stname: $!";
	print $handle "$st_now\n";
	close($handle);
	return;
}

sub set_last_stage
{
	my $stage = shift;
	my $stname = $st_prefix . "last.stage";
	my $handle;
	open($handle, '>', $stname) or die "opening $stname: $!";
	print $handle "$stage\n";
	close($handle);
	return;
}

sub get_last_stage
{
	my $stname = $st_prefix . "last.stage";
	return unless -e $stname;
	my $handle;
	open($handle, '<', $stname) or die "opening $stname: $!";
	my $stage = <$handle>;
	close($handle);
	chomp $stage;
	return $stage;
}


sub step_wanted
{
	my $step = shift;
	return $only_steps{$step} if (keys %only_steps);
	return !$skip_steps{$step} if (keys %skip_steps);
	return 1;    # default is everything is wanted
}

sub find_in_path
{
	my $what = shift;
	my $sep = $Config{path_sep};
	my @elements;
	if ($sep eq ';')
	{
		@elements = split(/;/, $ENV{PATH});
	}
	else
	{
		@elements = split(/:/, $ENV{PATH});
	}
	foreach my $pathelem (@elements)
	{
		return File::Spec->rel2abs($pathelem) if -f "$pathelem/$what";
	}
	return;
}

sub check_install_is_complete
{
	my $build_dir = shift;
	my $install_dir = shift;

	# settings that apply for MSVC
	my $tmp_loc = "$build_dir/tmp_install";
	my $bindir = "$tmp_loc/bin";
	my $libdir = "$tmp_loc/lib";
	my $suffix = '.dll';

	# adjust settings for non-MSVC

	# use a simplified test for meson - where we always install everything
	if (-e "$build_dir/meson-private")
	{
		$tmp_loc = "$tmp_loc/$install_dir";
		$bindir = "$tmp_loc/bin";
		$libdir = "$tmp_loc/lib";
		$libdir .= '/postgresql' unless $install_dir =~ /postgres|pgsql/;
		return (-d $bindir && -d $libdir);
	}
	elsif (-e "$build_dir/src/Makefile.global")    # i.e. not msvc
	{
		no warnings qw(once);
		my $make = $PGBuild::conf{make};
		$suffix = `cd $build_dir && $make show_dl_suffix`;
		chomp $suffix;
		$tmp_loc = "$tmp_loc/$install_dir";
		$bindir = "$tmp_loc/bin";
		$libdir = "$tmp_loc/lib";
		$libdir .= '/postgresql' unless $install_dir =~ /postgres|pgsql/;
	}

	# these files should be present if we've temp_installed everything,
	# and not if we haven't. The represent core, contrib and test_modules.
	my $res =
	  (      (-d $tmp_loc)
		  && (-f "$bindir/postgres" || -f "$bindir/postgres.exe")
		  && (-f "$libdir/hstore$suffix")
		  && (-f "$libdir/test_parser$suffix"));
	return $res;
}

sub spawn
{
	my $coderef = shift;
	my $pid = fork;
	if (defined($pid) && $pid == 0)
	{
		# call this rather than plain exit so we don't run the
		# END handler. see `perldoc -f exit`
		POSIX::_exit(&$coderef(@_));
	}
	return $pid;
}

sub save_install
{
	my $buildroot = shift;
	my $branch = shift;
	my $pgsql = shift;
	my $logfile = shift;
	my $prefix = shift;
	my $animal = $PGBuild::conf{animal};

	my $dest = "$buildroot/$prefix.$animal/$branch";

	if (!$saved)
	{
		rmtree($dest) if -d $dest;

		mkpath $dest;

		my $installdir = "$buildroot/$branch/inst";

		foreach my $idir (qw(bin lib share include))
		{
			copydir("$installdir/$idir", "$dest/$idir", "$logfile");
			return if $?;
		}

		$saved = 1;
	}

	return $dest;
}

sub copydir
{
	my ($from, $to, $logfile) = @_;

	# we assume tar and lz4 are available if this file exists
	if (-e "$from.tar.lz4" && !-d $from)
	{
		my $dir = dirname($from);
		system(qq{tar -I lz4 -C "$dir" -xf "$from.tar.lz4"});
		if (-d $from)
		{
			move $from, $to;
			return;
		}
	}
	my ($cp, $rd);
	if ($PGBuild::conf{using_msvc})
	{
		$cp = "robocopy /nfl /ndl /np /e ";
		$rd = qq{/LOG+:"$logfile" >nul};
	}
	else
	{
		$cp = "cp -r";
		$rd = qq{> "$logfile"};
	}
	system(qq{$cp "$from" "$to" $rd 2>&1});
	my $res = $?;
	$res = 0 if ($cp =~ /robocopy/ && $? >> 8 == 1);
	## no critic (RequireLocalizedPunctuationVars)
	$? = $res;
	return;
}

sub rmtree
{
	my $dir = shift;

	return unless -d $dir;

	# some Windows perls choke when calling rmtree if there are junctions
	# (e.g. pg_tblspc entries) so we provide our own.
	if ($PGBuild::conf{using_msvc})
	{
		# Explicitly invoke through cmd.exe rather than a bare "rmdir /q
		# /s $dir": cmd.exe's internal commands always take precedence
		# over any same-named external executable, so this is immune to
		# whatever else is on PATH (Windows itself never ships rmdir as a
		# standalone executable, only as a cmd.exe builtin - a bare
		# "rmdir ..." would let Perl's system() find and invoke a real
		# rmdir.exe/.com/.bat/.cmd from Git for Windows/a coreutils
		# package/MSYS2/etc directly instead, which doesn't understand /q
		# /s and can't remove a non-empty directory at all).
		#
		# This also avoids depending on any third-party rm/rmdir's own
		# junction handling being correct: cmd's own rmdir is what
		# reliably removes a junction (e.g. a test's pg_tblspc entry)
		# without recursing into its target and hitting permission errors
		# there, which was tried as a fallback here previously (rm -rf,
		# when a POSIX rmdir was detected on PATH) and did fail that way
		# on at least one real buildfarm run.
		system(qq{cmd /c "rmdir /q /s \"$dir\""});
	}
	else
	{
		File::Path::rmtree($dir);
	}
	return;
}

# Turn the "locales" config setting into a list of records, one per
# cluster to be built. An entry is either a bare string, which is the
# historical form and names a locale with no encoding specified, or a
# hashref with a "locale" and an optional "encoding".
#
# The record's locale is what initdb is given; its encoding is what
# initdb is given for --encoding, or undef to let initdb derive one from
# the locale, which is what the client has always done. Its label
# identifies the cluster everywhere else -- the data directory, the log
# file names, the stage names reported to the server -- so whitespace
# becomes dashes, as it did when the raw locale served that purpose.
sub normalize_locales
{
	my $raw = shift;
	my (@out, %seen);
	my $idx = 0;

	foreach my $entry (@{ $raw || [] })
	{
		my ($locale, $encoding);
		my $this_idx = $idx++;

		if (ref $entry eq 'HASH')
		{
			foreach my $k (sort keys %$entry)
			{
				croak "locales: unknown key '$k'"
				  unless $k eq 'locale' || $k eq 'encoding';
			}
			$locale = $entry->{locale};
			$encoding = $entry->{encoding};
		}
		elsif (ref $entry)
		{
			croak "locales: entry $this_idx is neither a string nor a hash";
		}
		else
		{
			$locale = $entry;
		}

		croak "locales: entry $this_idx has no locale"
		  unless defined $locale && $locale ne '';

		# The encoding ends up in a directory name and on the initdb
		# command line, so keep it to what an encoding name can be.
		# initdb accepts dashes and underscores in encoding names (see
		# clean_encoding_name() in src/common/encnames.c), so allow '-'
		# here too rather than just alphanumerics and underscore.
		croak "locales: bad encoding '$encoding'"
		  if defined $encoding && $encoding !~ /^[A-Za-z0-9_-]+$/;

		my $label = defined $encoding ? "$locale-$encoding" : $locale;
		$label =~ s/\s/-/g;

		croak "locales: duplicate label '$label'" if $seen{$label}++;

		push(@out,
			{ locale => $locale, encoding => $encoding, label => $label });
	}

	# The plain C cluster is where the run-once steps happen, so it has
	# to be present whatever the config says.
	unshift(@out, { locale => 'C', encoding => undef, label => 'C' })
	  unless $seen{'C'};

	return @out;
}

# Is the cluster with this label UTF8?
#
# When the config named an encoding we know the answer. When it did not,
# initdb derived one from the locale and the best available answer is
# what the locale's name says -- which is the test this replaced, kept
# here so the guess is made in one place rather than in each caller.
sub locale_is_utf8
{
	my $label = shift;

	foreach my $rec (@{ $PGBuild::conf{locales} || [] })
	{
		next unless $rec->{label} eq $label;
		if (defined $rec->{encoding})
		{
			# Compare canonically: initdb (via clean_encoding_name())
			# folds case and ignores '-' and '_' in encoding names, so
			# do the same here rather than requiring the owner's exact
			# spelling to be "UTF8".
			my $canon = uc $rec->{encoding};
			$canon =~ s/[-_]//g;
			return ($canon eq 'UTF8' ? 1 : 0);
		}
		return ($rec->{locale} =~ /utf8$/i ? 1 : 0);
	}
	return 0;
}

1;
