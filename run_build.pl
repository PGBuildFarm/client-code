#!/usr/bin/perl

=comment

Copyright (c) 2003-2024, Andrew Dunstan

See accompanying License file for license details

=cut

####################################################

=comment

 NAME: run_build.pl - script to run postgresql buildfarm

 SYNOPSIS:

  run_build.pl [option ...] [branchname]

 AUTHOR: Andrew Dunstan

 DOCUMENTATION:

  See https://wiki.postgresql.org/wiki/PostgreSQL_Buildfarm_Howto

 REPOSITORY:

  https://github.com/PGBuildFarm/client-code

=cut

###################################################

use strict;
use warnings;

our ($VERSION); $VERSION = 'REL_22';

# minimum version supported
use v5.14;    ## no critic (ProhibitVersionStrings)
use Config;
use Fcntl qw(:flock :seek);
use File::Path 'mkpath';
use File::Copy;
use File::Basename;
use File::Temp;
use File::Spec;
use IO::Handle;
use POSIX qw(:signal_h strftime);
use Data::Dumper;
use Cwd          qw(abs_path getcwd);
use File::Find   ();
use Scalar::Util qw(looks_like_number);

use FindBin;
use lib $FindBin::RealBin;

BEGIN
{
	unshift(@INC, $ENV{BFLIB}) if $ENV{BFLIB};
}

# use High Resolution stat times if the module is available
# this helps make sure we sort logfiles correctly
BEGIN
{
	eval { require Time::HiRes; Time::HiRes->import('stat'); };
}

# save a copy of the original enviroment for reporting
# save it early to reduce the risk of prior mangling
our ($orig_env);

BEGIN
{
	$orig_env = {};
	while (my ($k, $v) = each %ENV)
	{

		# report all the keys but only values for whitelisted settings
		# this is to stop leaking of things like passwords
		$orig_env->{$k} = (
			(
					 $k =~ /^PG(?!PASSWORD)|MAKE|CC|CPP|CXX|LD|LD_LIBRARY_PATH/
				  || $k =~ /^(HOME|LOGNAME|USER|PATH|SHELL|LIBRAR|INCLUDE)$/
				  || $k =~ /^BF_CONF_BRANCHES$/
			)
			? $v
			: 'xxxxxx'
		);
	}
}

use PGBuild::SCM;
use PGBuild::Options;
use PGBuild::WebTxn;
use PGBuild::Utils qw(:DEFAULT $st_prefix $logdirname $branch_root
  $steps_completed %skip_steps %only_steps $tmpdir
  $devnull $send_result_routine $ts_prefix);
use PGBuild::Log;

$send_result_routine = \&send_res;

# make sure we exit nicely on any normal interrupt
# so the cleanup handler gets called.
# that lets us stop the db if it's running and
# remove the inst and pgsql directories
# so the next run can start clean.

# can't rely on USR1 being present on Windows
my @usig = osname() !~ /msys|MSWin/ ? qw(USR1) : ();
foreach my $sig (qw(INT TERM HUP QUIT), @usig)
{
	$SIG{$sig} = \&interrupt_exit;
}

# copy command line before processing - so we can later report it
# unmunged

my @invocation_args = (@ARGV);

# process the command line
PGBuild::Options::fetch_options();

die "only one of --from-source and --from-source-clean allowed"
  if ($from_source && $from_source_clean);

die "only one of --skip-steps and --only-steps allowed"
  if ($skip_steps && $only_steps);

if ($testmode)
{
	$verbose = 1 unless $verbose;
	$forcerun = 1;
	$nostatus = 1;
	$nosend = 1;
}

$skip_steps ||= "";
if ($skip_steps =~ /\S/)
{
	%skip_steps = map { $_ => 1 } split(/\s+/, $skip_steps);
	$skip_steps{make} = 1 if $skip_steps{build};
}
$only_steps ||= "";
if ($only_steps =~ /\S/)
{
	%only_steps = map { $_ => 1 } split(/\s+/, $only_steps);
	$only_steps{make} = 1 if $only_steps{build};
}
our %skip_suites;
$skip_suites ||= "";
if ($skip_suites =~ /\S/)
{
	%skip_suites = map { $_ => 1 } split(/\s+/, $skip_suites);
}

our ($branch);
my $explicit_branch = shift;
my $from_source_branch = '';
if ($from_source || $from_source_clean)
{
	my $parent = basename(dirname($from_source || $from_source_clean));
	$from_source_branch = $parent if $parent =~ /^REL_?\d+(_\d+)_STABLE/;
}
$branch = $explicit_branch || $from_source_branch || 'HEAD';

print_help() if ($help);

#
# process config file
#
require $buildconf;

# get this here before we change directories
my @conf_stat = stat $buildconf;
my $buildconf_mod = $conf_stat[9];

PGBuild::Options::fixup_conf(\%PGBuild::conf, \@config_set);

# default buildroot
$PGBuild::conf{build_root} ||= abs_path(dirname(__FILE__)) . "/buildroot";

# get the config data into some local variables
my (
	$buildroot, $target,
	$animal, $aux_path,
	$trigger_exclude, $trigger_include,
	$secret, $keep_errs,
	$force_every, $make,
	$optional_steps, $use_vpath,
	$tar_log_cmd, $using_msvc,
	$extra_config, $make_jobs,
	$core_file_glob, $ccache_failure_remove,
	$wait_timeout, $use_accache,
	$use_valgrind, $valgrind_options,
	$use_installcheck_parallel, $max_load_avg,
	$use_discard_caches, $archive_reports,
	$using_meson, $meson_jobs,
	$meson_test_timeout
  )
  = @PGBuild::conf{
	qw(build_root target animal aux_path trigger_exclude
	  trigger_include secret keep_error_builds force_every make optional_steps
	  use_vpath tar_log_cmd using_msvc extra_config make_jobs core_file_glob
	  ccache_failure_remove wait_timeout use_accache
	  use_valgrind valgrind_options use_installcheck_parallel max_load_avg
	  use_discard_caches archive_reports using_meson meson_jobs
	  meson_test_timeout)
  };

$meson_test_timeout //= 3;

# default is 4 hours, except on Windows, where it doesn't work
if (osname() !~ /msys|MSWin/)
{
	$wait_timeout //= 4 * 60 * 60;
}
else
{
	print "wait_timeout not supported on Windows, ignoring\n"
	  if ($wait_timeout || 0 > 0);
	$wait_timeout = 0;
}

$ts_prefix = sprintf('%s:%-13s ', $animal, $branch);

if ($max_load_avg)
{
	eval { require Unix::Uptime; };
	if (!$@)
	{
		my ($load1, $load5, $load15) = Unix::Uptime->load();
		if ($load1 > $max_load_avg || $load5 > $max_load_avg)
		{
			print time_str(),
			  "Load average is too high ($load1, $load5, $load15)... exiting\n";
			exit 0;
		}
	}
	else
	{
		print STDERR time_str(),
		  "could not determine load average - not available ... exiting\n";
		exit 1;
	}
}

# default use_accache to on
$use_accache = 1 unless exists $PGBuild::conf{use_accache};

#default is no parallel build
$make_jobs ||= 1;

# default core file pattern is Linux, which used to be hardcoded
$core_file_glob ||= 'core*';
$PGBuild::Utils::core_file_glob = $core_file_glob;

# get check_warning from config if not on command line
$check_warnings = $PGBuild::conf{check_warnings}
  unless defined $check_warnings;

# legacy name
if (defined($PGBuild::conf{trigger_filter}))
{
	$trigger_exclude = $PGBuild::conf{trigger_filter};
}

my $scm_timeout_secs = $PGBuild::conf{scm_timeout_secs}
  || $PGBuild::conf{cvs_timeout_secs};

print scalar(localtime()), ": buildfarm run for $animal:$branch starting\n"
  if $verbose;

# $using_meson isn't finalized until finalize_build_system() runs (we need
# the checked-out source to know if meson.build exists), so this is only a
# tentative forcing of vpath for the checkout/path-setup code that runs
# before then. Keep the pre-forcing value so finalize_build_system() can
# correct $use_vpath if the tentative $using_meson turns out to be wrong.
my $configured_vpath = $use_vpath;
$use_vpath ||= $using_meson;

if (ref($force_every) eq 'HASH')
{
	$force_every = $force_every->{$branch} || $force_every->{default};
}

my ($config_opts, $meson_opts);

our ($buildport);

if (exists $PGBuild::conf{base_port})
{
	$buildport = $PGBuild::conf{base_port};
	if ($branch =~ /REL(\d+)_(\d+)/)
	{
		$buildport += (10 * ($1 - 7)) + $2;
	}
	elsif ($branch =~ /REL_(\d+)/)    # pattern used from REL_10_STABLE on
	{
		$buildport += 10 * ($1 - 7);
	}
}
else
{

	# support for legacy config style
	$buildport = $PGBuild::conf{branch_ports}->{$branch} || 5999;
}

$ENV{EXTRA_REGRESS_OPTS} = "--port=$buildport";

$tar_log_cmd ||= "tar -z -cf runlogs.tgz *.log";

$logdirname = "lastrun-logs";

if ($from_source || $from_source_clean)
{
	$from_source ||= $from_source_clean;
	die "source directory $from_source does not exist" unless -d $from_source;
	$from_source = abs_path($from_source)
	  unless File::Spec->file_name_is_absolute($from_source);

	# the source tree is already available under --from-source, so settle
	# $using_meson/$use_vpath now rather than waiting for
	# finalize_build_system() - otherwise the vpath-object-file check just
	# below, and $pgsql/module setup further down, would all still see the
	# stale tentative guess for animals that prefer meson but are building
	# a branch with no meson.build.
	finalize_vpath($from_source);

	# we need to know where the lock should go, so unless
	# they have explicitly said the branch let them know where
	# things are going.
	print
	  "branch not specified, locks, logs, ",
	  "build artefacts etc will go in $branch\n"
	  unless ($explicit_branch);
	$verbose ||= 1;
	$nosend = 1;
	$nostatus = 1;
	$logdirname = "fromsource-logs";

	if (!$from_source_clean && $use_vpath)
	{
		my $ofiles = 0;
		File::Find::find(sub { /\.o$/ && $ofiles++; }, "$from_source/src");
		if ($ofiles)
		{
			die "from source directory has object files. vpath build will fail";
		}
	}
}

# Records, not strings: see PGBuild::Utils::normalize_locales. Written
# back to the config as well, because TestCollateLinuxUTF8's setup routine
# reads this list directly, and locale_is_utf8() reads it on behalf of
# both that module and TestICU. Keep what the owner actually wrote (if
# anything) so the reported Script_Config shows their config, not the
# normalized records; get_script_config_dump() puts it back.
my $had_locales_config = exists $PGBuild::conf{locales};
my $orig_locales_config = $PGBuild::conf{locales};
my @locales = normalize_locales($PGBuild::conf{locales});
$PGBuild::conf{locales} = [@locales];

# sanity checks
# several people have run into these

if (`uname -s 2>&1 ` =~ /CYGWIN/i)
{
	my @procs = `ps -ef`;
	die "cygserver not running" unless (grep { /cygserver/ } @procs);
}
my $ccachedir = $PGBuild::conf{build_env}->{CCACHE_DIR};
if (!$ccachedir && $PGBuild::conf{use_default_ccache_dir})
{
	$ccachedir = "$buildroot/ccache-$animal";
	$ENV{CCACHE_DIR} = $ccachedir;
}
if ($ccachedir)
{

	# ccache is smart enough to create what you tell it is the cache dir, but
	# not smart enough to build the whole path. mkpath croaks on error, so
	# we just let it.

	mkpath $ccachedir;
	$ccachedir = abs_path($ccachedir);
}

# Msys perl doesn't always handle https so detect if it's there.
# If we're not sending this is all moot anyway.
my $use_auxpath = undef;

unless ($nosend)
{
	if (osname() eq 'msys' && $target =~ /^https/)
	{
		eval { require LWP::Protocol::https; };
		if ($@)
		{
			$aux_path ||= find_in_path('run_web_txn.pl');
			die "no aux_path in config file" unless $aux_path;
			$use_auxpath = 1;
		}
	}
}

# MSWin32 perl always says 0 for $>, and running as admin there should be ok
die "cannot run as root/Administrator"
  unless ($^O eq 'MSWin32' or $> > 0);

$st_prefix = $testmode ? "$animal-test." : "$animal.";

# set environment from config
while (my ($envkey, $envval) = each %{ $PGBuild::conf{build_env} })
{
	# ignore this setting for branches older than 15
	# it was enabled in 13 but TAP tests only worked from 15
	next
	  if $envkey eq 'PG_TEST_USE_UNIX_SOCKETS'
	  && $branch lt "REL_15_STABLE"
	  && $branch ne 'HEAD';
	$ENV{$envkey} = $envval;
}

# default directory for port locks in TAP tests
$ENV{PG_TEST_PORT_DIR} ||= $buildroot;

# clean up old port lock files that might be left from crashing/failing tests
foreach my $portlock (glob("$ENV{PG_TEST_PORT_DIR}/*.rsv"))
{
	lstat $portlock && -M _ > 7 && unlink $portlock;
}

# default value - supply unless set via the config file
# or calling environment
$ENV{PGCTLTIMEOUT} = 180 unless exists $ENV{PGCTLTIMEOUT};

# change to buildroot for this branch or die

die "no buildroot" unless $buildroot;

unless ($buildroot =~ m!^/!
	or ($using_msvc and $buildroot =~ m![a-z]:[/\\]!i))
{
	die "buildroot $buildroot not absolute";
}

mkpath $buildroot unless -d $buildroot;

die "$buildroot does not exist or is not a directory" unless -d $buildroot;

chdir $buildroot || die "chdir to $buildroot: $!";

my $oldmask = umask;
umask 0077 unless $using_msvc;

# try to keep temp files/directories on the same device ... this helps minimize
# cross-device issues with renaming etc.
unless (defined $ENV{TMPDIR})
{
	my $temp = "$buildroot/tmp";
	mkdir $temp unless -d $temp;
	$ENV{TMPDIR} = $temp;
}

# clean up old TMPDIR artefacts that might be left hanging around
foreach my $tmpobj (glob("$ENV{TMPDIR}/*"))
{
	next if -M $tmpobj < 7;
	unlink $tmpobj if -f _;
	rmtree $tmpobj if -d _;
}

# set up a temporary directory for extra configs, sockets etc
$tmpdir = File::Temp::tempdir(
	"buildfarm-XXXXXX",
	DIR => File::Spec->tmpdir,
	CLEANUP => 1
);
umask $oldmask unless $using_msvc;

my $vtmpdir = $tmpdir;
if (osname() =~ /msys/i)
{
	$tmpdir = `cygpath -a -m $tmpdir`;
	chomp $tmpdir;
}

my $scm = PGBuild::SCM->new(\%PGBuild::conf);
if (!$from_source)
{
	$scm->check_access($using_msvc);
}

mkpath $branch unless -d $branch;

chdir $branch || die "chdir to $buildroot/$branch";

# rename legacy status files/directories
foreach my $oldfile (glob("last*"))
{
	move $oldfile, "$st_prefix$oldfile";
}

# cleanup old kept error directories. First prune by number
prune_kept_error_trees();

# then prune by age - 10 days should be plenty
foreach my $kdir (glob("instkeep.* pgsqlkeep.*"))
{
	next unless -d $kdir;
	next unless -M _ > 10;
	rmtree($kdir);
}

$branch_root = getcwd();

my $pgsql;
$pgsql = compute_pgsql_path();

# set up modules
foreach my $module (@{ $PGBuild::conf{modules} })
{
	# TestDecoding is now redundant.
	next if $module eq 'TestDecoding';

	# fill in the name of the module here, so use double quotes
	# so everything BUT the module name needs to be escaped
	my $str = qq!
         require PGBuild::Modules::$module;
         PGBuild::Modules::${module}::setup(
              \$buildroot,
              \$branch,
              \\\%PGBuild::conf,
              \$pgsql);
    !;

	# the string is built at runtime so there is no option but
	# to use stringy eval
	eval $str;    ## no critic (ProhibitStringyEval)

	# make errors fatal
	die $@ if $@;
}

# acquire the lock

my $lockfile;
my $have_lock;

open($lockfile, ">", "builder.LCK") || die "opening lockfile: $!";

# only one builder at a time allowed per branch
# having another build running is not a failure, and so we do not output
# a failure message under this condition.
if ($from_source)
{
	die "acquiring lock in $buildroot/$branch/builder.LCK"
	  unless flock($lockfile, LOCK_EX | LOCK_NB);
}
elsif (!flock($lockfile, LOCK_EX | LOCK_NB))
{
	print "Another process holds the lock on "
	  . "$buildroot/$branch/builder.LCK. Exiting.\n"
	  if ($verbose > 1);
	exit(0);
}

my $installdir = "$buildroot/$branch/inst";

# recursively fix any permissions that might stop us removing the directories
# then remove old run artefacts if any, die if not possible
my $fix_perms = sub { chmod 0700, $_ unless -l $_; };
if (step_wanted('install'))
{
	File::Find::find($fix_perms, "inst") if -d "inst";
	rmtree("inst");
	die "$installdir exists!" if -e "inst";
}
unless ($from_source && !$use_vpath)
{
	File::Find::find($fix_perms, "$pgsql") if -d $pgsql;
	rmtree($pgsql);
	die "$pgsql exists!" if -e $pgsql;
}

# we are OK to run if we get here
$have_lock = 1;

# check if file present for forced run
my $forcefile = $st_prefix . "force-one-run";
if (-e $forcefile)
{
	$forcerun = 1;
	unlink $forcefile;
}

# try to allow core files to be produced.
# another way would be for the calling environment
# to call ulimit. We do this in an eval so failure is
# not fatal.
unless ($using_msvc)
{
	eval {
		require BSD::Resource;
		BSD::Resource->import();

		# explicit sub calls here. using & keeps compiler happy
		my $coreok = setrlimit(&RLIMIT_CORE, &RLIM_INFINITY, &RLIM_INFINITY);
		die "setrlimit" unless $coreok;
	};
	warn "failed to unlimit core size: $@" if $@ && $verbose > 1;
}

# the time we take the snapshot, sorta, really the start of the run
# take this value as early as possible to lower the risk of
# conflicts with other parallel runs
our ($now);
BEGIN { $now = time; }

# unless --avoid-ts-collisions is in use
if ($avoid_ts_collisions)
{
	# In this mode ensure that concurrent independent runs for the same animal
	# on different branches get slightly different snapshot timestamps,
	# to keep the server happy.
	# Not needed if running with run_branches.pl, as it already does this
	# for parallel runs.
	open(my $tslock, ">", "$buildroot/$animal.ts.LCK")
	  || die "opening tslock $!";

	# this is a blocking lock, so only one run at a time can get past here.
	die "acquiring lock on $buildroot/$animal.ts.LCK"
	  unless flock($tslock, LOCK_EX);
	$now = time;
	sleep 2;

	# release the lock;
	close($tslock);
}

my $dbstarted;

my $extraconf;

my $main_pid = $$;
my $waiter_pid;

my $exit_stage = "OK";

# cleanup handler for all exits
END
{
	# only do this block in the main process
	return unless (defined($main_pid) && $main_pid == $$);

	kill('TERM', $waiter_pid) if $waiter_pid;

	# save the exit status in case $? is mangled by system() calls below
	my $exit_status = $?;

	# if we have the lock we must already be in the build root, so
	# removing things there should be safe.
	# there should only be anything to cleanup if we didn't have
	# success.

	if (   $have_lock
		&& $PGBuild::conf{rm_worktrees}
		&& !$from_source)
	{
		# remove work tree on success, if configured
		$scm->rm_worktree();
	}

	if ($have_lock && -d "$pgsql")
	{
		if ($dbstarted)
		{
			chdir $installdir;
			system(qq{"bin/pg_ctl" -D data stop >$devnull 2>&1});
			foreach my $lrec (@locales)
			{
				my $loc = $lrec->{label};
				next unless -d "data-$loc";
				system(qq{"bin/pg_ctl" -D "data-$loc" stop >$devnull 2>&1});
			}
			chdir $branch_root;
		}
		if (!$from_source && $keep_errs && $exit_stage ne 'OK')
		{
			print "moving kept error trees\n" if $verbose;
			my $timestr = strftime "%Y-%m-%d_%H-%M-%S", localtime($now);
			unless (move("$pgsql", "pgsqlkeep.$timestr"))
			{
				print "error renaming '$pgsql' to 'pgsqlkeep.$timestr': $!";
			}
			if (-d "inst")
			{
				unless (move("inst", "instkeep.$timestr"))
				{
					print "error renaming 'inst' to 'instkeep.$timestr': $!";
				}
			}
			prune_kept_error_trees();
		}
		else
		{
			rmtree("inst") unless $keepall;
			rmtree("$pgsql") unless (($from_source && !$use_vpath) || $keepall);
		}

		# only keep the cache in cases of success, if config flag is set
		if ($ccache_failure_remove)
		{
			rmtree("$ccachedir") if $ccachedir;
		}
	}

	# get the modules to clean up after themselves
	process_module_hooks('cleanup');

	if ($have_lock)
	{
		if ($use_vpath && !$from_source)
		{
			# vpath builds leave some stuff lying around in the
			# source dir, unfortunately. This should clean it up.
			$scm->cleanup();
		}
		close($lockfile);
		unlink("builder.LCK");
	}

	$? = $exit_status;    ## no critic (RequireLocalizedPunctuationVars)
}

$waiter_pid = spawn(\&wait_timeout, $wait_timeout) if $wait_timeout > 0;

# Prepend the DEFAULT settings (if any) to any settings for the
# branch. Since we're mangling this, deep clone $extra_config
# so the config object is kept as given. This is done using
# Dumper() because the MSys DTK perl doesn't have Storable. This
# is less efficient but it hardly matters here for this shallow
# structure.
{
	## no critic (ProhibitStringyEval)
	eval Data::Dumper->Dump([$extra_config], ['extra_config']);
}

if ($extra_config && $extra_config->{DEFAULT})
{
	if (!exists $extra_config->{$branch})
	{
		$extra_config->{$branch} = $extra_config->{DEFAULT};
	}
	else
	{
		unshift(@{ $extra_config->{$branch} }, @{ $extra_config->{DEFAULT} });
	}
}

# adjust to new config setting name
if ($branch eq 'HEAD' || $branch ge 'REL_16')
{
	s/force_parallel_mode/debug_parallel_query/
	  foreach @{ $extra_config->{$branch} };
}

if ($use_discard_caches && ($branch eq 'HEAD' || $branch ge 'REL_14'))
{
	if (!exists $extra_config->{$branch})
	{
		$extra_config->{$branch} = ["debug_discard_caches = 1"];
	}
	else
	{
		push(@{ $extra_config->{$branch} }, "debug_discard_caches = 1");
	}
}

if ($extra_config && $extra_config->{$branch})
{
	my $tmpname = "$vtmpdir/bfextra.conf";
	open($extraconf, ">", "$tmpname") || die "opening $tmpname $!";
	$ENV{TEMP_CONFIG} = $tmpname;
	foreach my $line (@{ $extra_config->{$branch} })
	{
		print $extraconf "$line\n";
	}
	autoflush $extraconf 1;
}

$steps_completed = "";

my @changed_files;
my @changed_since_success;
my $last_status;
my $last_run_snap;
my $last_success_snap;
my $current_snap;
my $failed_stage_log;
my @filtered_files;
my $savescmlog = "";

$ENV{PGUSER} = 'buildfarm';

my $idname = ($nosend || $nostatus) ? 'ns-githead' : 'githead';

if ($from_source_clean)
{
	die "configure step needed for --from-source-clean"
	  unless step_wanted('configure');
	cleanlogs();    # do this here so we capture the "make dist" log
	print time_str(), "cleaning source in $pgsql ...\n";
	clean_from_source();
}
elsif (!$from_source)
{

	# see if we need to run the tests (i.e. if either something has changed or
	# we have gone over the force_every heartbeat time)

	print time_str(), "checking out source ...\n" if $verbose;

	my $timeout_pid;

	$timeout_pid = spawn(\&scm_timeout, $scm_timeout_secs)
	  if $scm_timeout_secs;

	$savescmlog = $scm->checkout($branch);

	print time_str(), "checking if build run needed ...\n"
	  if $verbose && !($testmode || $from_source);

	# transition to new time processing
	unlink "last.success";

	# get the timestamp data
	$last_status = find_last('status') || 0;
	$last_run_snap = find_last('run.snap');
	$last_success_snap = find_last('success.snap');
	my $last_stage = get_last_stage() || "";
	if ($last_stage =~ /-Git|Git-mirror/ && $last_status < (time - (3 * 3600)))
	{
		# force a rerun 3 hours after a git failure
		$forcerun = 1;
	}
	$forcerun = 1 unless (defined($last_run_snap));

	# updated by find_changed to last mtime of any file in the repo
	$current_snap = 0;

	# see if we need to force a build
	$last_status = 0
	  if ( $last_status
		&& $force_every
		&& $last_status + ($force_every * 3600) < $now);
	$last_status = 0 if $forcerun;

	# see what's changed since the last time we did work
	$scm->find_changed(
		\$current_snap, $last_run_snap, $last_success_snap,
		\@changed_files, \@changed_since_success
	);

	# defer processing module checkout until after the find_changed.
	# modules like PatchStack can add commits that will cause problems
	process_module_hooks('checkout', $savescmlog);

	if ($timeout_pid)
	{

		# don't kill me, I finished in time
		if (kill(SIGTERM, $timeout_pid))
		{

			# reap the zombie
			waitpid($timeout_pid, 0);
		}
	}

	$steps_completed = "SCM-checkout";

	#ignore changes to files specified by the trigger exclude filter, if any
	if (defined($trigger_exclude))
	{
		@filtered_files = grep { !m[$trigger_exclude] } @changed_files;
	}
	else
	{
		@filtered_files = @changed_files;
	}

	#ignore changes to files NOT specified by the trigger include filter, if any
	if (defined($trigger_include))
	{
		@filtered_files = grep { m[$trigger_include] } @filtered_files;
	}

	my $modules_need_run;

	process_module_hooks('need-run', \$modules_need_run);

	# if no build required do nothing
	if ($last_status && !@filtered_files && !$modules_need_run)
	{
		$scm->log_id($idname);    # update the githead.log for up-to-date checks
		print time_str(),
		  "No build required: last status = ", scalar(gmtime($last_status)),
		  " GMT, current snapshot = ", scalar(gmtime($current_snap)), " GMT,",
		  " changed files = ", scalar(@filtered_files), "\n"
		  if $verbose;
		rmtree("$pgsql");
		exit 0;
	}

	# get version info on both changed files sets
	# XXX modules support?

	$scm->get_versions(\@changed_files);
	$scm->get_versions(\@changed_since_success);

}    # end of unless ($from_source)

cleanlogs() unless ($from_source_clean || !step_wanted('configure'));

writelog('SCM-checkout', $savescmlog) unless $from_source;
$scm->log_id($idname) unless $from_source;

# modules such as PatchStack may have per-stage log files to write
# (e.g. patch_stack.log) from data gathered during the 'checkout' hook
# above; that hook runs before cleanlogs() empties lastrun-logs, so the
# actual write is deferred to this hook, which runs after cleanlogs()
process_module_hooks('post-checkout-log') unless $from_source;

# now we have the code we can determine the build system to use
finalize_build_system($from_source || "$branch_root/" . $scm->{target});

# $use_vpath may have been corrected above once $using_meson was finalized
# (e.g. an MSVC animal that prefers meson falling back to the legacy MSVC
# build on a branch with no meson.build), so recompute $pgsql to match;
# otherwise it would still point at the stale pre-finalization path.
$pgsql = compute_pgsql_path();

# copy/create according to vpath/scm settings

if ($use_vpath)
{
	my $str = $using_meson ? "meson" : "vpath";
	print time_str(), "creating $str build dir $pgsql ...\n" if $verbose;
	mkdir $pgsql || die "making $pgsql: $!";
}
elsif (!$from_source && $scm->copy_source_required())
{
	print time_str(), "copying source to $pgsql ...\n" if $verbose;

	$scm->copy_source($using_msvc);
}

process_module_hooks('setup-target');

# start working

set_last('status', $now) unless $nostatus;
set_last('run.snap', $current_snap) unless $nostatus;

my $started_times = 0;
my $dblaststartstop = 0;

# each of these routines will call send_result, which calls exit,
# on any error, so each step depends on success in the previous
# steps.

if (step_wanted('configure'))
{
	my $str = $using_meson ? "meson setup" : "configure";
	print time_str(), "running $str ...\n" if $verbose;

	configure();
}

# force this on to avoid meson errors on build
local $ENV{MSYS} = $ENV{MSYS} || "";
$ENV{MSYS} .= " winjitdebug" if ($using_meson);

# module configure has to wait until we have built and installed the base
# so see below

make();

meson_test_setup() if $using_meson;

make_check() unless $delay_check;

# contrib is built under the standard build step for msvc
make_contrib() unless ($using_msvc || $using_meson);

make_testmodules()
  unless ($using_msvc
	|| $using_meson
	|| ($branch ne 'HEAD' && $branch lt 'REL9_5'));

make_doc() if (check_optional_step('build_docs'));

make_install();

# contrib is installed under standard install for msvc
make_contrib_install() unless ($using_msvc || $using_meson);

make_testmodules_install()
  unless ($branch ne 'HEAD' && $branch lt 'REL9_5');

make_check() if $delay_check;

process_module_hooks('configure');

process_module_hooks('build');

process_module_hooks("check") unless $delay_check;

process_module_hooks('install');

process_module_hooks("check") if $delay_check;

if ($using_meson)
{
	run_meson_noninst_checks();
}
else
{
	make_misc_check();

	run_bin_tests();

	run_misc_tests();
}

foreach my $lrec (@locales)
{
	last unless step_wanted('install');

	# Everything below identifies the cluster by its label. Only initdb
	# needs the locale and encoding themselves.
	my $locale = $lrec->{label};

	print time_str(), "setting up db cluster ($locale)...\n" if $verbose;

	initdb($lrec);

	do
	{
		# silence warning about uninitialized value, on e.g. frogmouth.
		delete $ENV{TMPDIR} unless defined $ENV{TMPDIR};

		local %ENV = %ENV;
		if (!$using_msvc && osname() !~ /msys|MSWin/)
		{
			$ENV{PGHOST} = $tmpdir;
		}
		elsif ($ENV{PG_TEST_USE_UNIX_SOCKETS})
		{
			$ENV{PGHOST} = $tmpdir;
		}
		else
		{
			$ENV{PGHOST} = 'localhost';
		}

		print time_str(), "starting db ($locale)...\n" if $verbose;

		start_db($locale);

		make_install_check($locale);

		process_module_hooks('installcheck', $locale)
		  if step_wanted('install-check');

		if ($using_meson)
		{
			# restart the db to clear the log file
			print time_str(), "restarting db ($locale)...\n" if $verbose;

			stop_db($locale);
			start_db($locale);

			run_meson_install_checks($locale);
		}
		else
		{
			if (   -d "$pgsql/src/test/isolation"
				&& $locale eq 'C'
				&& step_wanted('isolation-check'))
			{
				# restart the db to clear the log file
				print time_str(), "restarting db ($locale)...\n" if $verbose;

				stop_db($locale);
				start_db($locale);

				print time_str(), "running make isolation check ...\n"
				  if $verbose;
				make_isolation_check($locale);
			}

			if (
				step_wanted('pl-install-check')
				&& (
					(
						!$using_msvc
						&& (grep { /--with-(perl|python|tcl)/ } @$config_opts)
					)
					|| (
						$using_msvc
						&& (   defined($config_opts->{perl})
							|| defined($config_opts->{python})
							|| defined($config_opts->{tcl}))
					)
				)
			  )
			{
				# restart the db to clear the log file
				print time_str(), "restarting db ($locale)...\n" if $verbose;

				stop_db($locale);
				start_db($locale);

				print time_str(), "running make PL installcheck ($locale)...\n"
				  if $verbose;

				make_pl_install_check($locale);
			}

			if (step_wanted('contrib-install-check'))
			{
				# restart the db to clear the log file
				print time_str(), "restarting db ($locale)...\n" if $verbose;

				stop_db($locale);
				start_db($locale);

				print time_str(),
				  "running make contrib installcheck ($locale)...\n"
				  if $verbose;

				make_contrib_install_check($locale);
			}

			unless (!step_wanted('testmodules-install-check')
				|| ($branch ne 'HEAD' && $branch lt 'REL9_5'))
			{
				print time_str(), "restarting db ($locale)...\n" if $verbose;

				stop_db($locale);
				start_db($locale);

				print time_str(),
				  "running make test-modules installcheck ($locale)...\n"
				  if $verbose;

				make_testmodules_install_check($locale);
			}
		}    # end of non-meson block

		print time_str(), "stopping db ($locale)...\n" if $verbose;

		stop_db($locale);

	};    # end of do block with local %ENV

	process_module_hooks('locale-end', $locale);

	rmtree("$installdir/data-$locale")
	  unless $keepall;
}

if (!$using_meson && step_wanted('ecpg-check'))
{
	print time_str(), "running make ecpg check ...\n" if $verbose;

	make_ecpg_check();
}

if ((check_optional_step('find_typedefs') || $find_typedefs)
	&& step_wanted('find-typedefs'))
{
	print time_str(), "running find_typedefs ...\n" if $verbose;

	find_typedefs();
}

# if we get here everything went fine ...

my $saved_config = get_config_summary();

if ($use_valgrind)
{
	# error out if there are non-empty valgrind logs
	my @vglines =
	  run_log("grep -l VALGRINDERROR- ${st_prefix}$logdirname/*.log");
	do { $_ = basename $_; $_ =~ s/\.log$//; }
	  foreach @vglines;
	if (@vglines)
	{
		unshift(@vglines,
			"=== Valgrind errors were found at the following stage(s):\n");
		send_result('Valgrind', 1, \@vglines);
	}
}

rmtree("inst") unless $keepall;    # only keep failures
rmtree("$pgsql") unless ($keepall || ($from_source && !$use_vpath));

print(time_str(), "OK\n") if $verbose;

send_result("OK");

exit;

############## end of main program ###########################

# remove kept error directories beyond the number configured to keep
sub prune_kept_error_trees
{
	return unless (looks_like_number($keep_errs) && $keep_errs >= 0);
	foreach my $pref ('inst', 'pgsql')
	{
		# relies on glob returning data in name order, so essentially date order
		my @dirs = glob("${pref}keep.*");
		my $k = $keep_errs < @dirs ? $keep_errs : @dirs;
		splice(@dirs, -$k) if $k > 0;
		foreach my $dir (@dirs)
		{
			next unless -d $dir;
			rmtree($dir);
		}
	}
	return;
}

sub print_help
{
	print qq!
usage: $0 [options] [branch]

 where options are one or more of:

  --nosend                  = don't send results
  --nostatus                = don't set status files
  --force                   = force a build run (ignore status files)
  --from-source=/path       = use source in path, not from SCM
  or
  --from-source-clean=/path = same as --from-source, run make distclean first
  --find-typedefs           = extract list of typedef symbols
  --config=/path/to/file    = alternative location for config file
  --keepall                 = keep directories if an error occurs
  --verbose[=n]             = verbosity (default 1) 2 or more = huge output.
  --quiet                   = suppress normal error messages
  --test                    = short for --nosend --nostatus --verbose --force
  --skip-steps=list         = skip certain steps
  --only-steps=list         = only do certain steps, not allowed with skip-steps
  --schedule=name           = use different schedule in check and installcheck
  --tests=list              = just run these tests in check and installcheck
  --check-warnings          = turn compiler warnings into errors
  --delay-check             = defer check step until after install steps

Default branch is HEAD. Usually only the --config option should be necessary.

!;
	exit(0);
}

sub check_optional_step
{
	my $step = shift;
	my $oconf;

	return unless ref($oconf = $optional_steps->{$step});
	if ($oconf->{branches})
	{
		return unless grep { $_ eq $branch } @{ $oconf->{branches} };
	}

	my ($sec, $min, $hour, $mday, $mon, $year, $wday, $yday, $isdst) =
	  localtime(time);
	return if (exists $oconf->{min_hour} && $hour < $oconf->{min_hour});
	return if (exists $oconf->{max_hour} && $hour > $oconf->{max_hour});
	return
	  if (exists $oconf->{dow}
		&& !grep { $_ == $wday } @{ $oconf->{dow} });

	my $last_step = $last_status = find_last("$step") || 0;

	return
	  if (exists($oconf->{min_hours_since})
		&& time < $last_step + (3600 * $oconf->{min_hours_since}));
	set_last("$step") unless $nostatus;

	return 1;
}

sub clean_from_source
{
	my $command;
	if ($using_msvc)
	{
		$command = "cd $pgsql && src\\tools\\msvc\\clean dist";
	}
	else
	{
		$command = "cd $pgsql && $make distclean";
	}

	my @makeout = run_log($command);
	my $status = $? >> 8;
	writelog('distclean', \@makeout);
	print "======== distclean log ===========\n", @makeout if ($verbose > 1);
	send_result('distclean', $status, \@makeout) if $status;
	return;
}

sub interrupt_exit
{
	my $signame = shift;
	print "Exiting on signal $signame\n";
	if ($signame eq 'USR1')
	{
		# send_res() and possibly $pgsql use paths relative to this
		chdir $branch_root;

		# Get the details first, so they show the state at the timeout and
		# not the results of our killing things.
		my @report = timeout_report();

		# Stop whatever is running. Otherwise it would carry on while we
		# send the result and then remove the build tree from under it.
		my $killed = kill_descendants(30, $waiter_pid || ());
		print "killed $killed processes that ignored SIGTERM\n"
		  if $killed && $verbose;
		my (undef, $start) = running_command();
		my $stopped = defined $start ? stop_postmasters($pgsql, $start) : 0;
		print "stopped $stopped leftover postmasters\n"
		  if $stopped && $verbose;
		send_result("timedout", 1, \@report);
	}
	exit(1);
}

# Describe what was going on when the run timed out: the running command, the
# end of its output, and the end of any test logs it has written.
sub timeout_report
{
	my @report = ("timed out after $wait_timeout secs\n");
	my ($command, $start, $outfile) = running_command();
	return @report unless defined $command;

	my $elapsed = time - $start;
	push(@report,
		"\ncommand running at timeout (for $elapsed secs):\n$command\n",
		"\nThe command was then terminated, so any later errors in"
		  . " lastcommand.log are probably due to that.\n");

	my $log = PGBuild::Log->new("timedout");
	$log->add_log_lines($outfile, file_tail($outfile, 50_000))
	  if -s $outfile;

	# test logs written to since the command started
	my @logs;
	my $wanted = sub {
		if (-d $_ && /^(?:\.git|tmp_install|pgdata.*|data)$/)
		{
			$File::Find::prune = 1;
			return;
		}
		return
		  unless $_ eq 'regression.diffs'
		  || basename($File::Find::dir) eq 'log';
		my @st = stat($_);
		push(@logs, [ $File::Find::name, $st[9] ])
		  if @st && -f _ && $st[7] > 0 && $st[9] >= $start;
	};
	File::Find::find($wanted, $pgsql) if $pgsql && -d $pgsql;

	# most recent first, and don't send an unreasonable amount
	my $bytes_left = 5_000_000;
	foreach my $file (map { $_->[0] } sort { $b->[1] <=> $a->[1] } @logs)
	{
		last if $bytes_left <= 0;
		my $tail = file_tail($file, 200_000);
		$bytes_left -= length($tail);
		$log->add_log_lines($file, $tail);
	}
	push(@report, "\n", $log->log_string);
	return @report;
}

# Return the last $max bytes or so of a file, starting at a line boundary.
# The file might be in use, so don't fail if it has gone.
sub file_tail
{
	my ($file, $max) = @_;
	open(my $handle, '<', $file) || return "could not open: $!\n";
	my $skipped = (-s $handle) - $max;
	if ($skipped > 0)
	{
		seek($handle, $skipped, 0);
		$skipped += length(<$handle> // '');
	}
	local $/ = undef;
	my $contents = <$handle> // '';
	close($handle);
	$contents = "[... first $skipped bytes omitted ...]\n$contents"
	  if $skipped > 0;
	return $contents;
}

sub check_make
{
	# don't use run_log here - we haven't got the lock yet and we might
	# well cut the legs off a running command
	my @out = `$make -v 2>&1`;
	return unless ($? == 0 && grep { /GNU Make/ } @out);
	return 'OK';
}

# Computes the build directory: the vpath/meson build dir when vpath is in
# play, otherwise the from-source tree or SCM checkout path directly. Must
# be recomputed whenever $use_vpath/$using_meson change (see finalize_vpath
# and its callers).
sub compute_pgsql_path
{
	return $from_source
	  ? ($use_vpath ? "$branch_root/pgsql.build" : $from_source)
	  : $scm->get_build_path($use_vpath || $using_meson);
}

# Settles $using_meson/$use_vpath from their tentative pre-checkout guesses
# once the source tree ($src) is known, by checking whether it actually has
# meson.build. Idempotent - safe to call more than once for the same $src,
# which lets --from-source settle this before $pgsql/modules are set up
# while finalize_build_system() still redoes it (harmlessly) later.
sub finalize_vpath
{
	my $src = shift;
	my $has_meson_build = $src && -e "$src/meson.build";

	# If the source tree has no meson.build there's no way to use meson,
	# regardless of what the config or branch-age check said. Fall back to
	# autoconf silently.
	$using_meson = undef unless $has_meson_build;

	# Redo the vpath forcing now $using_meson is final, so a branch that
	# turned out not to have meson.build doesn't keep the vpath forcing
	# from the earlier tentative guess (e.g. old branches on an animal
	# that otherwise prefers meson).
	$use_vpath = $configured_vpath || $using_meson;
	return;
}

# Called after the source is in place (either checked out, or pre-existing
# under --from-source). Finalizes the tentative $using_meson/$use_vpath
# decision via finalize_vpath(). Also does the config_opts/meson_opts
# cleanup and the GNU-make / MSVC checks that depend on the final answer.
sub finalize_build_system
{
	my $src = shift;
	finalize_vpath($src);

	if ($using_meson)
	{
		$meson_opts = $PGBuild::conf{meson_opts};
		delete $PGBuild::conf{config_opts};
	}
	else
	{
		$config_opts = $PGBuild::conf{config_opts};
		delete $PGBuild::conf{meson_opts};

		# make sure we are using GNU make (except for MSVC)
		unless ($using_msvc)
		{
			die "$make is not GNU Make - please fix config file"
			  unless check_make();
		}

		die "cannot use vpath with MSVC"
		  if ($using_msvc && $use_vpath);
	}
	return;
}

sub make
{
	return unless step_wanted('make');
	print time_str(), "running build ...\n" if $verbose;

	my (@makeout);
	if ($using_meson)
	{
		my $jflag = defined($meson_jobs) ? " --jobs=$meson_jobs" : "";
		@makeout = run_log("meson compile -C $pgsql --verbose $jflag");
		move "$pgsql/meson-logs/meson-log.txt", "$pgsql/meson-logs/compile.log";
		if (-s "$pgsql/meson-logs/compile.log")
		{
			my $log = PGBuild::Log->new("compile");
			$log->add_log("$pgsql/meson-logs/compile.log");
			push(@makeout, $log->log_string);
		}
	}
	elsif ($using_msvc)
	{
		chdir "$pgsql/src/tools/msvc";
		@makeout = run_log("perl build.pl");
		chdir $branch_root;
	}
	else
	{
		my $make_cmd = $make;
		$make_cmd = "$make -j $make_jobs"
		  if ($make_jobs > 1);
		@makeout = run_log("cd $pgsql && $make_cmd");
	}
	my $status = $? >> 8;
	writelog('build', \@makeout);
	print "======== make log ===========\n", @makeout if ($verbose > 1);
	$status ||= check_make_log_warnings('build', $verbose) if $check_warnings;
	send_result('Build', $status, \@makeout) if $status;
	$steps_completed .= " Build";
	return;
}

sub make_doc
{
	return unless step_wanted('make-doc');
	print time_str(), "building docs ...\n" if $verbose;

	my (@makeout);
	if ($using_meson)
	{
		my $extra_targets = $PGBuild::conf{extra_doc_targets} || "";
		my @targs = split(/\s+/, $extra_targets);
		s!^!doc/src/sgml/! foreach @targs;
		$extra_targets = join(' ', @targs);
		@makeout =
		  run_log("cd $pgsql && ninja doc/src/sgml/html $extra_targets");
	}
	elsif ($using_msvc)
	{
		chdir "$pgsql/src/tools/msvc";
		@makeout = run_log("perl builddoc.pl");
		chdir $branch_root;
	}
	else
	{
		my $extra_targets = $PGBuild::conf{extra_doc_targets} || "";
		@makeout =
		  run_log("cd $pgsql/doc/src/sgml && $make html $extra_targets");
	}
	my $status = $? >> 8;
	writelog('make-doc', \@makeout);
	print "======== make doc log ===========\n", @makeout if ($verbose > 1);
	send_result('Doc', $status, \@makeout) if $status;
	$steps_completed .= " Doc";
	return;
}

sub make_install
{
	return unless step_wanted('install');
	print time_str(), "running install ...\n" if $verbose;

	my @makeout;
	if ($using_meson)
	{
		@makeout = run_log("meson install -C $pgsql ");
		move "$pgsql/meson-logs/meson-log.txt", "$pgsql/meson-logs/install.log";
		my $log = PGBuild::Log->new("install");
		if (-s "$pgsql/meson-logs/install.log")
		{
			$log->add_file("$pgsql/meson-logs/install.log");
			push(@makeout, $log->log_string);
		}
	}
	elsif ($using_msvc)
	{
		chdir "$pgsql/src/tools/msvc";
		@makeout = run_log(qq{perl install.pl "$installdir"});
		chdir $branch_root;
	}
	else
	{
		@makeout = run_log("cd $pgsql && $make install");
	}
	my $status = $? >> 8;
	writelog('make-install', \@makeout);
	print "======== make install log ===========\n", @makeout if ($verbose > 1);
	send_result('Install', $status, \@makeout) if $status;

	# On Windows and Cygwin avoid path problems associated with DLLs
	# by copying them to the bin dir where the system will pick them
	# up regardless.

	foreach my $dll (glob("$installdir/lib/*pq.dll"))
	{
		my $dest = "$installdir/bin/" . basename($dll);
		copy($dll, $dest);
		chmod 0755, $dest;
	}

	# make sure the installed libraries come first in dynamic load paths

	if (my $ldpath = $ENV{LD_LIBRARY_PATH})
	{
		$ENV{LD_LIBRARY_PATH} = "$installdir/lib:$ldpath";
	}
	else
	{
		$ENV{LD_LIBRARY_PATH} = "$installdir/lib";
	}
	if (my $ldpath = $ENV{DYLD_LIBRARY_PATH})
	{
		$ENV{DYLD_LIBRARY_PATH} = "$installdir/lib:$ldpath";
	}
	else
	{
		$ENV{DYLD_LIBRARY_PATH} = "$installdir/lib";
	}
	if ($using_msvc)
	{
		$ENV{PATH} = "$installdir/bin;$ENV{PATH}";
	}
	else
	{
		$ENV{PATH} = "$installdir/bin:$ENV{PATH}";
	}

	$steps_completed .= " Install";
	return;
}

sub make_contrib
{

	# part of build under msvc
	return unless step_wanted('make') && step_wanted('make-contrib');
	print time_str(), "running make contrib ...\n" if $verbose;

	my $make_cmd = $make;
	$make_cmd = "$make -j $make_jobs"
	  if ($make_jobs > 1);
	my @makeout = run_log("cd $pgsql/contrib && $make_cmd");
	my $status = $? >> 8;
	writelog('make-contrib', \@makeout);
	print "======== make contrib log ===========\n", @makeout if ($verbose > 1);
	$status ||= check_make_log_warnings('make-contrib', $verbose)
	  if $check_warnings;
	send_result('Contrib', $status, \@makeout) if $status;
	$steps_completed .= " Contrib";
	return;
}

sub make_testmodules
{
	return unless step_wanted('testmodules');
	print time_str(), "running make testmodules ...\n" if $verbose;

	my $make_cmd = $make;
	$make_cmd = "$make -j $make_jobs"
	  if ($make_jobs > 1);
	my @makeout = run_log("cd $pgsql/src/test/modules && $make_cmd");
	my $status = $? >> 8;
	writelog('make-testmodules', \@makeout);
	print "======== make testmodules log ===========\n", @makeout
	  if ($verbose > 1);
	$status ||= check_make_log_warnings('make-testmodules', $verbose)
	  if $check_warnings;
	send_result('TestModules', $status, \@makeout) if $status;
	$steps_completed .= " TestModules";
	return;
}

sub make_contrib_install
{
	return
	  unless (step_wanted('make-contrib')
		and step_wanted('install'));
	print time_str(), "running make contrib install ...\n"
	  if $verbose;

	# part of install under msvc
	my $tmp_inst = abs_path($pgsql) . "/tmp_install";
	my $cmd =
	  "cd $pgsql/contrib && $make install && $make DESTDIR=$tmp_inst install";
	my @makeout = run_log($cmd);
	my $status = $? >> 8;
	writelog('install-contrib', \@makeout);
	print "======== make contrib install log ===========\n", @makeout
	  if ($verbose > 1);
	send_result('ContribInstall', $status, \@makeout) if $status;
	$steps_completed .= " ContribInstall";
	return;
}

sub make_testmodules_install
{
	return if $using_msvc && !$using_meson;
	return
	  unless (step_wanted('testmodules')
		and step_wanted('install'));
	print time_str(), "running testmodules install ...\n"
	  if $verbose;

	my @out;
	if ($using_meson)
	{
		# for meson, the test setup installs these in the tmp_dir but
		# the install procedure doesn't install them in $installdir, so
		# do that using a special "compile" target
		my $cmd = "meson compile -C $pgsql install-test-files";
		@out = run_log($cmd);
	}
	else
	{
		# for autoconf, we need to install them in both $tmp_install
		# and $installdir
		my $tmp_inst = abs_path($pgsql) . "/tmp_install";
		my $cmd = "cd $pgsql/src/test/modules  && "
		  . "$make install && $make DESTDIR=$tmp_inst install";
		@out = run_log($cmd);
	}
	my $status = $? >> 8;
	writelog('install-testmodules', \@out);
	print "======== testmodules install log ===========\n", @out
	  if ($verbose > 1);
	send_result('TestModulesInstall', $status, \@out) if $status;
	$steps_completed .= " TestModulesInstall";
	return;
}

sub initdb
{
	my $lrec = shift;
	my $locale = $lrec->{label};
	$started_times = 0;
	my @initout;

	my $abspgsql = File::Spec->rel2abs($pgsql);

	chdir $installdir;

	my $initdbopts = qq{-A trust -U buildfarm --locale="$lrec->{locale}"};

	# Only when the config asked for one. Otherwise initdb derives the
	# encoding from the locale, which is what it has always done here.
	$initdbopts .= qq{ --encoding="$lrec->{encoding}"}
	  if defined $lrec->{encoding};

	if ($use_discard_caches && ($branch eq 'HEAD' || $branch ge 'REL_14'))
	{
		$initdbopts .= " --discard-caches";
	}

	@initout = run_log(qq{"bin/initdb" $initdbopts data-$locale});

	my $status = $? >> 8;

	if (!$status)
	{
		my $handle;
		open($handle, ">>", "$installdir/data-$locale/postgresql.conf")
		  || die "opening $installdir/data-$locale/postgresql.conf: $!";

		print $handle "\n# Configuration added by buildfarm client\n\n";

		if ($ENV{PG_TEST_USE_UNIX_SOCKETS}
			|| (!$using_msvc && osname() !~ /msys|MSWin/))
		{
			# postgres treats backslash as escape
			my $tmpd = $tmpdir;
			$tmpd =~ s!\\!/!g;
			my $param =
			  ($branch le 'REL9_2_STABLE' && $branch ne 'HEAD')
			  ? "unix_socket_directory"
			  : "unix_socket_directories";
			print $handle "$param = '$tmpd'\n";
			print $handle "listen_addresses = ''\n";
		}
		else
		{
			print $handle "listen_addresses = 'localhost'\n";
		}

		foreach my $line (@{ $extra_config->{$branch} })
		{
			print $handle "$line\n";
		}
		close($handle);

		if (!$ENV{PG_TEST_USE_UNIX_SOCKETS}
			&& ($using_msvc || osname() =~ /msys|MSWin/))
		{
			my $pg_regress;

			if ($using_msvc && !$using_meson)
			{
				$pg_regress = "$abspgsql/Release/pg_regress/pg_regress";
				unless (-e "$pg_regress.exe")
				{
					$pg_regress =~ s/Release/Debug/;
				}
			}
			else
			{
				$pg_regress = "$abspgsql/src/test/regress/pg_regress";
			}
			my $roles =
			  $branch ne 'HEAD' && $branch lt 'REL9_5'
			  ? "buildfarm,dblink_regression_test"
			  : "buildfarm";
			my $setauth = "--create-role $roles --config-auth";
			my @lines = run_log("$pg_regress $setauth data-$locale");
			$status = $? >> 8;
			push(@initout, "======== set config-auth ======\n", @lines);
		}

	}

	chdir $branch_root;

	writelog("initdb-$locale", \@initout);
	print "======== initdb log ($locale) ===========\n", @initout
	  if ($verbose > 1);
	send_result("Initdb-$locale", $status, \@initout) if $status;
	$steps_completed .= " Initdb-$locale";
	return;
}


sub _meson_env
{
	my %env;

	# these should be safe to appear on the log and could be required
	# for running tests
	my @safe_set = qw(
	  PATH
	  LANG LC_CTYPE LC_COLLATE LC_MESSAGES LC_MONETARY LC_NUMERIC LC_TIME
	  PGUSER PGHOST PG_TEST_PORT_DIR PG_TEST_EXTRA
	  PG_TEST_USE_UNIX_SOCKETS PG_REGRESS_SOCK_DIR
	  SystemRoot TEMP TMP TMPDIR MSYS TZ
	  TEMP_CONFIG  PGCTLTIMEOUT
	  USER USERNAME USERDOMAIN);

	foreach my $setting (@safe_set, keys %{ $PGBuild::conf{build_env} })
	{
		my $v = $ENV{$setting};
		$env{$setting} = $v if $v;
	}
	return %env;
}

sub start_valgrind_db
{
	# run the postmaster under valgrind.
	# subroutine is run in a child process.

	my $locale = shift;
	my $vgstarted_times = shift;
	chdir 'inst';
	my $source = $from_source || '../pgsql';
	open(STDOUT, ">", "logfile") || die "opening valgrind log";
	open(STDERR, ">&STDOUT")    ## no critic (InputOutput::ProhibitTwoArgOpen)
	  || die "duping STDOUT for valgrind";
	my $supp = "--suppressions=$source/src/tools/valgrind.supp";
	my $markers = "--error-markers=VALGRINDERROR-BEGIN,VALGRINDERROR-END";
	my $pgcmd = "bin/postgres -D data-$locale";
	system("valgrind $valgrind_options $supp $markers $pgcmd");
	return $? >> 8;
}

sub start_db
{

	my $locale = shift;
	$started_times++;
	if (-e "$installdir/logfile")
	{

		# give Windows some breathing room if necessary
		sleep(5) if osname() =~ /msys|MSWin|cygwin/;
		unlink "$installdir/logfile";
		sleep(5) if osname() =~ /msys|MSWin|cygwin/;
	}

	if ($use_valgrind)
	{
		# can't use pg_ctl with valgrind, so we spawn a child process to run
		# the postmaster. We don't wait for it, it will be shut down when we
		# call stop_db and reaped when the main run ends.

		spawn(\&start_valgrind_db, $locale, $started_times);

		# postmaster takes a while to start up under valgrind.
		# We need to wait for it. We need to see the pid and socket files
		# before continuing.

		my $pidfile = "$installdir/data-$locale/postmaster.pid";
		my $socketfile = "$tmpdir/.s.PGSQL.$buildport";

		# wait until the database has started. Under valgrind it can
		# take a while
		foreach (1 .. 600)
		{
			last if -e $pidfile && -e $socketfile;
			sleep 1;
		}
		die "cannot find $pidfile and $socketfile"
		  unless -e $pidfile
		  && -e $socketfile;

		# wait until we can ping the database. can also take a while
		foreach (1 .. 100)
		{
			system(
				"$installdir/bin/psql -c 'select 1' postgres > /dev/null 2>&1");
			last unless $?;
			sleep(1);
		}
	}
	else
	{
		# must use -w here or we get horrid FATAL errors from trying to
		# connect before the db is ready
		# clear log file each time we start
		# seem to need an intermediate file here to get round Windows bogosity

		# we need to redirect input from devnull to avoid issues on msys2
		chdir($installdir);
		my $cmd =
		  qq{"bin/pg_ctl" -D data-$locale -l logfile -w start <$devnull >startlog 2>&1};
		system($cmd);
	}

	my $status = $? >> 8;
	chdir($branch_root);

	my @ctlout = ();
	@ctlout = file_lines("$installdir/startlog")
	  if -s "$installdir/startlog";

	if (-s "$installdir/logfile")
	{
		my @loglines = file_lines("$installdir/logfile");
		push(@ctlout, "=========== db log file ==========\n", @loglines);
	}
	sleep 1 while time < $dblaststartstop + 2;
	writelog("startdb-$locale-$started_times", \@ctlout);
	print "======== start db ($locale) : $started_times log ========\n", @ctlout
	  if ($verbose > 1);
	if ($status)
	{
		chdir($installdir);
		system(qq{"bin/pg_ctl" -D data-$locale stop >/dev/null 2>&1});
		chdir($branch_root);
		send_result("StartDb-$locale:$started_times", $status, \@ctlout);
	}
	$dbstarted = 1;
	$dblaststartstop = time;
	return;
}

sub stop_db
{
	my $locale = shift;
	my $logpos = -s "$installdir/logfile" || 0;
	chdir($installdir);
	my $cmd = qq{"bin/pg_ctl" -D data-$locale stop >stoplog 2>&1};
	system($cmd);
	my $status = $? >> 8;
	chdir($branch_root);
	if ($use_valgrind)
	{
		# Valgrind might take a while to stop
		# We need to wait for it. We need to see the absences of the
		# pid and socket files before continuing.

		my $pidfile = "$installdir/data-$locale/postmaster.pid";
		my $socketfile = "$tmpdir/.s.PGSQL.$buildport";

		foreach (1 .. 600)
		{
			last unless (-e $pidfile || -e $socketfile);
			sleep 1;
		}
		die "still have $pidfile or $socketfile"
		  if -e $pidfile
		  || -e $socketfile;
	}
	my @ctlout = file_lines("$installdir/stoplog");

	if (-s "$installdir/logfile")
	{
		# get contents from where log file ended before we tried to shut down.
		my @loglines = file_lines("$installdir/logfile", $logpos);
		push(@ctlout, "=========== db log file ==========\n", @loglines);
	}
	sleep 1 while time < $dblaststartstop + 2;
	writelog("stopdb-$locale-$started_times", \@ctlout);
	print "======== stop db ($locale): $started_times log ==========\n", @ctlout
	  if ($verbose > 1);
	send_result("StopDb-$locale:$started_times", $status, \@ctlout) if $status;
	$dbstarted = undef;
	$dblaststartstop = time;
	return;
}

sub make_install_check
{
	my $locale = shift;
	return unless step_wanted('install-check');
	print time_str(), "running installcheck ($locale)...\n" if $verbose;

	my @checklog;
	if ($using_meson)
	{
		local %ENV = _meson_env();
		my $jflag = defined($meson_jobs) ? " --num-processes=$meson_jobs" : "";
		@checklog = run_log(
			"meson test -t $meson_test_timeout $jflag -v -C $pgsql --no-rebuild --print-errorlogs --setup running --suite regress-running --logbase regress-installcheck-$locale"
		);
	}
	elsif ($using_msvc)
	{
		my $parallel = $use_installcheck_parallel ? "parallel" : "";
		chdir "$pgsql/src/tools/msvc";
		@checklog = run_log("perl vcregress.pl installcheck $parallel");
		chdir $branch_root;
	}
	else
	{
		my $chktarget =
		  $use_installcheck_parallel
		  ? 'installcheck-parallel'
		  : 'installcheck';
		if ($schedule && -s $schedule)
		{
			$chktarget =
			  'TESTS=--schedule=' . abs_path($schedule) . " installcheck-tests";
		}
		elsif ($tests)
		{
			$chktarget = 'TESTS=' . qq{"$tests"} . " installcheck-tests";
		}
		@checklog = run_log("cd $pgsql/src/test/regress && $make $chktarget");
	}
	my $status = $? >> 8;
	my @logfiles = (
		"$pgsql/src/test/regress/regression.diffs",
		"$pgsql/testrun/regress-running/regress/regression.diffs",
		"inst/logfile"
	);
	my $log = PGBuild::Log->new("check");
	$log->add_logs($status, @logfiles);
	if ($status)
	{
		my @trace =
		  get_stack_trace("$installdir/bin", "$installdir/data-$locale");
		$log->add_log_lines("stack-trace", \@trace) if @trace;
	}

	move("$pgsql/testrun", "$pgsql/install-check-$locale-testrun");

	push(@checklog, $log->log_string);
	writelog("install-check-$locale", \@checklog);
	print "======== make installcheck log ===========\n", @checklog
	  if ($verbose > 1);
	send_result("InstallCheck-$locale", $status, \@checklog) if $status;
	$steps_completed .= " InstallCheck-$locale";
	return;
}

sub make_contrib_install_check
{
	my $locale = shift;
	return unless step_wanted('contrib-install-check');
	my @checklog;

	# skip TAP tests - they are called elsewhere
	unless ($using_msvc)
	{
		@checklog =
		  run_log(
			"cd $pgsql/contrib && $make USE_MODULE_DB=1 TAP_TESTS= installcheck"
		  );
	}
	else
	{
		chdir "$pgsql/src/tools/msvc";
		@checklog = run_log("perl vcregress.pl contribcheck");
		chdir $branch_root;
	}
	my $status = $? >> 8;
	my @logs = glob("$pgsql/contrib/*/regression.diffs");
	my $log = PGBuild::Log->new("contrib_install_check");
	$log->add_logs($status, "inst/logfile", @logs);
	if ($status)
	{
		my @trace =
		  get_stack_trace("$installdir/bin", "$installdir/data-$locale");
		$log->add_log_lines("stack-trace", \@trace) if @trace;
	}
	push(@checklog, $log->log_string);
	writelog("contrib-install-check-$locale", \@checklog);
	print "======== make contrib installcheck log ===========\n", @checklog
	  if ($verbose > 1);
	send_result("ContribCheck-$locale", $status, \@checklog) if $status;
	$steps_completed .= " ContribCheck-$locale";
	return;
}

sub meson_test_setup
{
	return unless step_wanted("check");

	# we run test setup separately so we can pass test arguments
	# in the check stage
	local %ENV = _meson_env();
	my @log = run_log(
		"meson test -C $pgsql --logbase testsetup --no-rebuild --suite setup");

	print time_str(), "running meson test setup ...\n"
	  if $verbose;

	my $log = PGBuild::Log->new("testsetup");
	$log->add_log("$pgsql/meson-logs/testsetup.txt");
	push(@log, $log->log_string);

	my $status = $? >> 8;

	writelog('test-setup', \@log);
	print "======== meson test setup log ===========\n", @log
	  if ($verbose > 1);

	send_result('TestSetup', $status, \@log) if $status;
	$steps_completed .= " TestSetup";
	return;
}

# run tests for all the installcheck suites meson knows about
sub run_meson_install_checks
{
	my $locale = shift;
	return unless step_wanted('misc-install-check');
	local %ENV = _meson_env();
	print time_str(), "running meson misc installchecks ($locale) ...\n"
	  if $verbose;

	# clean out old logs etc
	unlink "$pgsql/meson-logs/installcheckworld.txt";
	rmtree $_ foreach glob("$pgsql/testrun/*-running");

	my $jflag = defined($meson_jobs) ? " --num-processes=$meson_jobs" : "";

	# skip regress, done by make_installcheck
	# skip isolation and ecpg, done with misc checks
	my $skip =
	  "--no-suite regress-running --no-suite isolation-running --no-suite ecpg-running";
	foreach my $sk (keys %skip_suites)
	{
		$skip .= " --no-suite $sk-running";
	}

	my @checklog = run_log(
		"meson test -t $meson_test_timeout $jflag -C $pgsql --setup running --print-errorlogs --no-rebuild --logbase installcheckworld $skip"
	);

	my @fails = grep { !-e (dirname($_) . "/test.success") }
	  glob("$pgsql/testrun/*/*/test.start");

	my $status = (0 < @fails);

	my @faildirs = map { dirname $_ } @fails;
	my (@miscdirs, @moddirs, @contribdirs, @otherdirs);
	foreach my $dir (@faildirs)
	{
		my $sname = basename(dirname($dir));
		$sname =~ s/-running$//;
		if (-e "pgsql/src/test/$sname")
		{
			push @miscdirs, $dir;
		}
		elsif (-e "pgsql/src/test/modules/$sname")
		{
			push @moddirs, $dir;
		}
		elsif (-e "pgsql/contrib/$sname")
		{
			push @contribdirs, $dir;
		}
		else
		{
			push @otherdirs, $dir;
		}
	}

	@miscdirs = sort @miscdirs;
	@moddirs = sort @moddirs;
	@contribdirs = sort @contribdirs;
	@otherdirs = sort @otherdirs;

	@faildirs = (@miscdirs, @moddirs, @contribdirs, @otherdirs);

	my $log = PGBuild::Log->new("misc-installcheck-$locale");
	$log->add_log("$pgsql/meson-logs/installcheckworld.txt");
	foreach my $dir (@faildirs)
	{
		$log->add_log($_) foreach ("$dir/regression.diffs", glob("$dir/log/*"));
	}

	# add all the rest of the logs after the failure logs
	foreach my $dir (glob("$pgsql/testrun/*/*"))
	{
		next unless -e "$dir/test.success";
		$log->add_log($_) foreach (glob("$dir/log/regress_log*"));
	}
	push(@checklog, $log->log_string);

	move("$pgsql/testrun", "$pgsql/misc-installcheck-$locale-testrun");

	if ($status)
	{
		my $first = $faildirs[0];
		$first = basename(dirname $first);
		$first =~ s/-running$//;
		writelog("$first-installcheck-$locale", \@checklog);
		print @checklog if ($verbose > 1);
		send_result("${first}InstallCheck-$locale", $status, \@checklog);
	}
	else
	{
		writelog("misc-installcheck-$locale", \@checklog);
		print @checklog if ($verbose > 1);
		$steps_completed .= " MiscInstallCheck-$locale";
	}
	return;
}

# run tests for all the non-installcheck suites meson knows about
sub run_meson_noninst_checks
{
	return unless step_wanted('misc-check');
	local %ENV = _meson_env();

	print time_str(), "running meson misc tests ...\n" if $verbose;

	# move windows executables aside so that the TAP tests find them from
	# the tmp_install rather than where they are built.
	foreach my $file (glob("$pgsql/src/bin/*/*.exe"))
	{
		my $exe = basename $file;
		next if $exe =~ /built-/;
		(my $dest = $file) =~ s/$exe/built-$exe/;
		move $file, $dest;
	}

	my $jflag = defined($meson_jobs) ? " --num-processes $meson_jobs" : "";

	# skip setup, already done
	# skip regress, done by make_check
	my $skip = "--no-suite setup --no-suite regress";
	foreach my $sk (keys %skip_suites)
	{
		$skip .= " --no-suite $sk";
	}
	my @checklog = run_log(
		"meson test -t $meson_test_timeout $jflag -C $pgsql --print-errorlogs --no-rebuild --logbase checkworld $skip"
	);

	my @fails = grep { !-e (dirname($_) . "/test.success") }
	  glob("$pgsql/testrun/*/*/test.start");

	my $status = (0 < @fails);

	my @faildirs = map { dirname $_ } @fails;
	my (@bindirs, @miscdirs, @moddirs, @contribdirs, @otherdirs);
	foreach my $dir (@faildirs)
	{
		my $sname = basename(dirname($dir));
		if (-e "pgsql/src/bin/$sname")
		{
			push @bindirs, $dir;
		}
		elsif (-e "pgsql/src/test/$sname")
		{
			push @miscdirs, $dir;
		}
		elsif (-e "pgsql/src/test/modules/$sname")
		{
			push @moddirs, $dir;
		}
		elsif (-e "pgsql/contrib/$sname")
		{
			push @contribdirs, $dir;
		}
		else
		{
			push @otherdirs, $dir;
		}
	}

	@bindirs = sort @bindirs;
	@miscdirs = sort @miscdirs;
	@moddirs = sort @moddirs;
	@contribdirs = sort @contribdirs;
	@otherdirs = sort @otherdirs;

	@faildirs = (@bindirs, @miscdirs, @moddirs, @contribdirs, @otherdirs);

	my $log = PGBuild::Log->new("misc-check");
	$log->add_log("$pgsql/meson-logs/checkworld.txt");
	foreach my $dir (@faildirs)
	{
		$log->add_log($_) foreach ("$dir/regression.diffs", glob("$dir/log/*"));

		# need to look for pg_upgrade output buried deep
		if (basename(dirname($dir)) eq 'pg_upgrade')
		{
			my $proc = sub {
				$File::Find::name =~ m!\Wpg_upgrade_output.d\W!
				  && -f $_
				  && $_ !~ /pg_upgrade_dump_.*custom/
				  && $log->add_log($File::Find::name);
			};
			File::Find::find($proc, $dir);
		}
	}

	# add all the rest of the logs after the failure logs
	foreach my $dir (glob("$pgsql/testrun/*/*"))
	{
		next unless -e "$dir/test.success";
		$log->add_log($_) foreach (glob("$dir/log/regress_log*"));
	}
	push(@checklog, $log->log_string);

	move("$pgsql/testrun", "$pgsql/misc-check-testrun");

	if ($status)
	{
		my $first = $faildirs[0];
		$first = basename(dirname $first);
		writelog("$first-check", \@checklog);
		print @checklog if ($verbose > 1);
		send_result("${first}Check", $status, \@checklog);
	}
	else
	{
		writelog("misc-check", \@checklog);
		print @checklog if ($verbose > 1);
		$steps_completed .= " MiscCheck";
	}
	return;
}

# run the modules that can't be run with installcheck
sub make_misc_check
{
	return if $using_msvc;
	return unless step_wanted('misc-check');
	my @checklog;
	my $status = 0;
	my @dirs = glob("$pgsql/src/test/modules/* $pgsql/contrib/*");
	return unless @dirs;
	print time_str(), "running make check miscellaneous modules ...\n"
	  if $verbose;
	my $temp_inst_ok = check_install_is_complete($pgsql, $installdir);
	my $instflags = $temp_inst_ok ? "NO_TEMP_INSTALL=yes" : "";
	my $log = PGBuild::Log->new("misc-check");

	foreach my $dir (@dirs)
	{
		next unless -e "$dir/Makefile";
		my $makefile = file_contents("$dir/Makefile");
		next unless $makefile =~ /^NO_INSTALLCHECK/m;
		my $test = basename($dir);

		# skip redundant TAP tests which are called elsewhere
		my @out = run_log("cd $dir && $make $instflags TAP_TESTS= check");
		my $module_status = $? >> 8;
		$status ||= $module_status;
		push(@checklog, "=========== Module $test check =============\n", @out);
		my @logs =
		  glob("$dir/*.diffs $dir/*/*.diffs $dir/log/*.log $dir/*/log/*.log");
		$log->add_logs($module_status, @logs);
	}
	push(@checklog, $log->log_string);
	return unless ($status || @checklog);
	writelog("misc-check", \@checklog);
	print @checklog if ($verbose > 1);
	send_result("MiscCheck", $status, \@checklog) if $status;
	$steps_completed .= " MiscCheck";
	return;
}

sub make_testmodules_install_check
{
	my $locale = shift;
	return unless step_wanted('testmodules-install-check');

	# remove logs from previous steps
	foreach my $olog (
		glob("$pgsql/src/test/modules/*/regression.diffs"),
		glob("$pgsql/src/test/modules/*/tmp_check/log/*")
	  )
	{
		unlink $olog;
	}
	my @checklog;
	unless ($using_msvc)
	{
		# skip TAP tests - they are called elsewhere
		my $cmd =
		  "cd $pgsql/src/test/modules && $make USE_MODULE_DB=1 TAP_TESTS= installcheck";
		@checklog = run_log($cmd);
	}
	else
	{
		chdir "$pgsql/src/tools/msvc";
		@checklog = run_log("perl vcregress.pl modulescheck");
		chdir $branch_root;
	}
	my $status = $? >> 8;
	my $log = PGBuild::Log->new("testmodules-install-check-$locale");
	my @logs = (
		glob("$pgsql/src/test/modules/*/regression.diffs"),
		glob("$pgsql/src/test/modules/*/tmp_check/log/*")
	);
	push(@logs, "inst/logfile");
	$log->add_logs($status, @logs);
	if ($status)
	{
		my @trace = get_stack_trace("$installdir/bin", "$installdir/data");
		$log->add_log_lines("stack-trace", \@trace) if @trace;
	}
	push(@checklog, $log->log_string);
	writelog("testmodules-install-check-$locale", \@checklog);
	print "======== make testmodules installcheck log ===========\n", @checklog
	  if ($verbose > 1);
	send_result("TestModulesCheck-$locale", $status, \@checklog) if $status;
	$steps_completed .= " TestModulesCheck-$locale";
	return;
}

sub make_pl_install_check
{
	my $locale = shift;
	return unless step_wanted('pl-install-check');
	my @checklog;
	unless ($using_msvc)
	{
		@checklog =
		  run_log("cd $pgsql/src/pl && $make USE_MODULE_DB=1 installcheck");
	}
	else
	{
		chdir("$pgsql/src/tools/msvc");
		@checklog = run_log("perl vcregress.pl plcheck");
		chdir($branch_root);
	}
	my $status = $? >> 8;
	my @logs = (
		glob("$pgsql/src/pl/*/regression.diffs"),
		glob("$pgsql/src/pl/*/*/regression.diffs")
	);
	push(@logs, "inst/logfile");
	my $log = PGBuild::Log->new("pl-installcheck-$locale");
	$log->add_logs($status, @logs);
	if ($status)
	{
		my @trace =
		  get_stack_trace("$installdir/bin", "$installdir/data-$locale");
		$log->add_log_lines("stack-trace", \@trace) if @trace;
	}
	push(@checklog, $log->log_string);
	writelog("pl-install-check-$locale", \@checklog);
	print "======== make pl installcheck log ===========\n", @checklog
	  if ($verbose > 1);
	send_result("PLCheck-$locale", $status, \@checklog) if $status;

	# only report PLCheck as a step if it actually tried to do anything
	$steps_completed .= " PLCheck-$locale"
	  if (grep { /pg_regress|Checking pl/ } @checklog);
	return;
}

sub make_isolation_check
{
	my $locale = shift;
	return unless step_wanted('isolation-check');
	my @makeout;
	unless ($using_msvc)
	{
		my $cmd =
		  "cd $pgsql/src/test/isolation && $make NO_LOCALE=1 installcheck";
		@makeout = run_log($cmd);
	}
	else
	{
		chdir "$pgsql/src/tools/msvc";
		@makeout = run_log("perl vcregress.pl isolationcheck");
		chdir $branch_root;
	}

	my $status = $? >> 8;

	my $log = PGBuild::Log->new("isolation-check");

	# get the log files and the regression diffs
	my @logs = glob("$pgsql/src/test/isolation/log/*.log");
	push(@logs, "inst/logfile");
	unshift(@logs, "$pgsql/src/test/isolation/regression.diffs")
	  if (-e "$pgsql/src/test/isolation/regression.diffs");
	unshift(@logs, "$pgsql/src/test/isolation/output_iso/regression.diffs")
	  if (-e "$pgsql/src/test/isolation/output_iso/regression.diffs");
	$log->add_logs($status, @logs);
	if ($status)
	{
		my @trace =
		  get_stack_trace("$installdir/bin", "$installdir/data-$locale");
		$log->add_log_lines("stack-trace", \@trace) if @trace;
	}
	push(@makeout, $log->log_string);
	writelog('isolation-check', \@makeout);
	print "======== make isolation check logs ===========\n", @makeout
	  if ($verbose > 1);

	send_result('IsolationCheck', $status, \@makeout) if $status;
	$steps_completed .= " IsolationCheck";
	return;
}

sub run_tap_test
{
	my $dir = shift;
	my $testname = shift;
	my $is_install_check = shift;

	my $taptarget = $is_install_check ? "installcheck" : "check";

	return unless step_wanted("$testname-$taptarget");

	# fix path temporarily on msys
	my $save_path = $ENV{PATH};
	if (osname() eq 'msys' && $branch ne 'HEAD' && $branch lt 'REL_10')
	{
		my $perlpathdir = dirname($Config{perlpath});
		$ENV{PATH} = "$perlpathdir:$ENV{PATH}";
	}

	my $temp_inst_ok = check_install_is_complete($pgsql, $installdir);
	my @makeout;

	my $pflags = "PROVE_FLAGS=--timer";
	if (exists $ENV{PROVE_FLAGS})
	{
		$pflags =
		  $ENV{PROVE_FLAGS}
		  ? qq[PROVE_FLAGS="$ENV{PROVE_FLAGS}"]
		  : "";
	}

	if ($using_msvc)
	{
		local $ENV{NO_TEMP_INSTALL} = $temp_inst_ok ? "1" : "0";
		my $test = substr($dir, length("$pgsql/"));
		chdir "$pgsql/src/tools/msvc";
		@makeout = run_log("perl vcregress.pl taptest $pflags $test");
		chdir $branch_root;
	}
	else
	{
		my $instflags = $temp_inst_ok ? "NO_TEMP_INSTALL=yes" : "";

		my $flags = "$pflags $instflags";

		# From release 12, "make check" in a PGXS module also runs its
		# REGRESS and ISOLATION suites, which are run elsewhere. Run only
		# the TAP tests here.
		$flags .= " REGRESS= ISOLATION="
		  if ($branch eq 'HEAD' || $branch ge 'REL_12');

		@makeout = run_log("cd $dir && $make NO_LOCALE=1 $flags $taptarget");
	}

	my $status = $? >> 8;

	my $captarget = $is_install_check ? "InstallCheck" : "Check";
	my $captest = $testname;

	my $log = PGBuild::Log->new("$captest$captarget");

	my @logs = glob("$dir/tmp_check/log/* $dir/log/*");

	$log->add_logs($status, @logs);

	if ($status)
	{
		my @trace = get_stack_trace("$pgsql/tmp_install/$installdir/bin",
			"$dir/tmp_check");
		$log->add_log_lines("stack-trace", \@trace) if @trace;
	}

	push(@makeout, $log->log_string);

	writelog("$testname-$taptarget", \@makeout);
	print "======== make $testname-$taptarget log ===========\n", @makeout
	  if ($verbose > 1);

	# restore path
	$ENV{PATH} = $save_path;

	send_result("$captest$captarget", $status, \@makeout) if $status;
	$steps_completed .= " $captest$captarget";
	return;
}

sub run_bin_tests
{
	return unless step_wanted('bin-check');

	# don't run unless the tests have been enabled
	if ($using_msvc)
	{
		return unless $config_opts->{tap_tests};
	}
	else
	{
		return unless grep { $_ eq '--enable-tap-tests' } @$config_opts;
	}

	foreach my $bin (glob("$pgsql/src/bin/*"))
	{
		next unless -d "$bin/t";
		my $testname = basename($bin);
		next unless step_wanted("bin-$testname");
		print time_str(), "running bin test $testname ...\n" if $verbose;
		run_tap_test($bin, $testname, undef);
	}
	return;
}

sub run_misc_tests
{
	return unless step_wanted('misc-check');

	# don't run unless the tests have been enabled
	if ($using_msvc)
	{
		return unless $config_opts->{tap_tests};
	}
	else
	{
		return unless grep { $_ eq '--enable-tap-tests' } @$config_opts;
	}

	my @extra_tap = ();
	@extra_tap = split(/\s+/, $ENV{PG_TEST_EXTRA})
	  if exists $ENV{PG_TEST_EXTRA};

	foreach my $test (qw(recovery subscription authentication), @extra_tap)
	{
		next
		  if $test eq 'authentication'
		  && ($using_msvc || osname() eq 'msys');
		next unless -d "$pgsql/src/test/$test/t";
		next unless step_wanted("misc-$test");
		print time_str(), "running test misc-$test ...\n" if $verbose;
		run_tap_test("$pgsql/src/test/$test", $test, undef);
	}


	my $using_ssl =
		$using_msvc
	  ? $config_opts->{openssl}
	  : (grep { $_ eq '--with-openssl' } @$config_opts);

	## no critic (CodeLayout::ProhibitHardTabs)
	foreach my $testdir (
		glob(
			"$pgsql/src/test/modules/*
			 $pgsql/src/interfaces/*
			 $pgsql/src/tools/*"
		)
	  )
	{
		my $testname = basename($testdir);
		next if $testname =~ /ssl/ && !$using_ssl;
		next unless -d "$testdir/t";
		next if $using_msvc && $testname =~ /pg_bsd_indent|test_escape/;
		next unless step_wanted("module-$testname");
		print time_str(), "running misc test module-$testname ...\n"
		  if $verbose;
		run_tap_test("$testdir", "module-$testname", undef);
	}

	foreach my $testdir (glob("$pgsql/contrib/*"))
	{
		next unless -d "$testdir/t";
		my $testname = basename($testdir);

		# can't test it if we haven't built it
		my @obj = glob("$testdir/*.o $testdir/*.obj");
		next unless scalar @obj;

		# skip sepgsql unless it's marked for testing
		next
		  if $testname eq 'sepgsql'
		  && ($ENV{PG_TEST_EXTRA} // "") !~ /\bsepgsql\b/;
		next unless step_wanted("contrib-$testname");
		print time_str(), "running contrib test $testname ...\n" if $verbose;
		run_tap_test("$testdir", "contrib-$testname", undef);
	}

	return;
}

sub make_check
{
	return unless step_wanted('check');
	print time_str(), "running basic regression tests ...\n" if $verbose;

	my @makeout;
	if ($using_meson)
	{
		# prevent meson from logging the whole environment,
		# see its issue 5328
		local %ENV = _meson_env();
		if ($using_msvc)
		{
			# not sure why we need to do this for msvc, but it works
			my $inst = $installdir;
			$inst =~ s/^[a-z]://i;
			my $abs_pgsql = abs_path($pgsql);
			$ENV{PATH} = "$abs_pgsql/tmp_install$inst/bin;$ENV{PATH}";
		}
		my $jflag = defined($meson_jobs) ? " --num-processes=$meson_jobs" : "";
		@makeout = run_log(
			"meson test -t $meson_test_timeout $jflag -C $pgsql --logbase checklog --print-errorlogs --no-rebuild --suite regress --test-args=--no-locale"
		);
	}
	elsif ($using_msvc)
	{
		chdir "$pgsql/src/tools/msvc";
		@makeout = run_log("perl vcregress.pl check");
		chdir $branch_root;
	}
	else
	{
		my $chktarget = "check";
		if ($schedule && -s $schedule)
		{
			$chktarget =
			  'TESTS=--schedule=' . abs_path($schedule) . " check-tests";
		}
		elsif ($tests)
		{
			$chktarget = 'TESTS=' . qq{"$tests"} . " check-tests";
		}

		@makeout =
		  run_log("cd $pgsql/src/test/regress && $make NO_LOCALE=1 $chktarget");
	}

	my $status = $? >> 8;

	my $log = PGBuild::Log->new("check");

	# get the log files and the regression diffs
	my @logs =
	  glob(
		"$pgsql/src/test/regress/log/*.log $pgsql/tmp_install/log/* $pgsql/*/checklog.txt $pgsql/testrun/regress/regress/log/*"
	  );
	unshift @logs, "$_/regression.diffs"
	  foreach ("$pgsql/src/test/regress", "$pgsql/testrun/regress/regress");

	# meson output is unchanged for now
	$log->add_logs($status || $using_meson, @logs);
	my $base = "$pgsql/src/test/regress/tmp_check";
	if ($status)
	{
		my $binloc =
		  -d "$pgsql/tmp_install"
		  ? "$pgsql/tmp_install"
		  : "$base/install";
		my @trace = get_stack_trace("$binloc$installdir/bin", "$base/data");
		$log->add_log_lines("stack-trace", \@trace) if @trace;
	}
	else
	{
		rmtree($base)
		  unless $keepall;
	}

	move("$pgsql/testrun", "$pgsql/check-testrun");

	push(@makeout, $log->log_string);
	writelog('check', \@makeout);
	print "======== make check logs ===========\n", @makeout
	  if ($verbose > 1);

	send_result('Check', $status, \@makeout) if $status;
	$steps_completed .= " Check";
	return;
}

sub make_ecpg_check
{
	return unless step_wanted('ecpg-check');
	my @makeout;
	my $ecpg_dir = "$pgsql/src/interfaces/ecpg";
	my $temp_inst_ok = check_install_is_complete($pgsql, $installdir);
	if ($using_msvc)
	{
		local $ENV{NO_TEMP_INSTALL} = $temp_inst_ok ? "1" : "0";
		chdir "$pgsql/src/tools/msvc";
		@makeout = run_log("perl vcregress.pl ecpgcheck");
		chdir $branch_root;
	}
	else
	{
		my $instflags = $temp_inst_ok ? "NO_TEMP_INSTALL=yes" : "";

		@makeout =
		  run_log("cd  $ecpg_dir && $make NO_LOCALE=1 $instflags check");
	}
	my $status = $? >> 8;

	my $log = PGBuild::Log->new("ecpg-check");

	# get the log files and the regression diffs
	my @logs = glob("$ecpg_dir/test/log/*.log");
	unshift(@logs, "$ecpg_dir/test/regression.diffs")
	  if (-e "$ecpg_dir/test/regression.diffs");
	$log->add_logs($status, @logs);
	if ($status)
	{
		my $base = "$ecpg_dir/test/regress/tmp_check";
		my @trace =
		  get_stack_trace("$base/install$installdir/bin", "$base/data");
		$log->add_log_lines("stack-trace", \@trace) if @trace;
	}
	push(@makeout, $log->log_string);
	writelog('ecpg-check', \@makeout);
	print "======== make ecpg check logs ===========\n", @makeout
	  if ($verbose > 1);

	send_result('ECPG-Check', $status, \@makeout) if $status;
	$steps_completed .= " ECPG-Check";
	return;
}

# replace previous use of external egrep -A
sub _dump_filter
{
	my ($lines, $tag, $context) = @_;
	my @output;
	while (@$lines)
	{
		my $line = shift @$lines;
		if (index($line, $tag) > -1)
		{
			push(@output, splice(@$lines, 0, $context));
		}
	}
	return @output;
}

sub find_typedefs
{
	# work around the fact that ucrt/binutils objdump is far slower
	# than the one in msys/binutils
	local $ENV{PATH} = $ENV{PATH};
	$ENV{PATH} = "/usr/bin:$ENV{PATH}" if osname() eq 'msys';

	my ($hostobjdump) = grep { /--host=/ } @$config_opts;
	$hostobjdump ||= "";
	$hostobjdump =~ s/--host=(.*)/$1-objdump/;
	my $objdump = 'objdump';
	my $sep = $using_msvc ? ';' : ':';

	# if we have a hostobjdump, find out which of it and objdump is in the path
	foreach my $p (split(/$sep/, $ENV{PATH}))
	{
		last unless $hostobjdump;
		last if (-e "$p/objdump" || -e "$p/objdump.exe");
		if (-e "$p/$hostobjdump" || -e "$p/$hostobjdump.exe")
		{
			$objdump = $hostobjdump;
			last;
		}
	}
	my @err = `$objdump -W 2>&1`;
	my @readelferr = `readelf -w 2>&1`;
	my $using_osx = (`uname` eq "Darwin\n");
	my @testfiles;
	my %syms;
	my @dumpout;
	my @flds;

	if ($using_osx)
	{

		# On OS X, we need to examine the .o files
		# exclude ecpg/test, which pgindent does too
		my $obj_wanted = sub {
			/^.*\.o\z/s
			  && !($File::Find::name =~ m!/ecpg/test/!s)
			  && push(@testfiles, $File::Find::name);
		};

		File::Find::find($obj_wanted, $pgsql);
	}
	else
	{

		# Elsewhere, look at the installed executables and shared libraries
		@testfiles = (
			glob("$installdir/bin/*"),
			glob("$installdir/lib/*"),
			glob("$installdir/lib/postgresql/*")
		);
	}
	foreach my $bin (@testfiles)
	{
		next if $bin =~ m!bin/(ipcclean|pltcl_)!;
		next unless -f $bin;
		next if -l $bin;                        # ignore symlinks to plain files
		next if $bin =~ m!/postmaster.exe$!;    # sometimes a copy not a link

		if ($using_osx)
		{
			# no run_log due to redirections.
			@dumpout = `dwarfdump $bin 2>/dev/null`;
			@dumpout = _dump_filter(\@dumpout, 'TAG_typedef', 2);
			foreach (@dumpout)
			{
				## no critic (RegularExpressions::ProhibitCaptureWithoutTest)
				@flds = split;
				if (@flds == 3)
				{
					# old format
					next unless ($flds[0] eq "AT_name(");
					next unless ($flds[1] =~ m/^"(.*)"$/);
					$syms{$1} = 1;
				}
				elsif (@flds == 2)
				{
					# new format
					next unless ($flds[0] eq "DW_AT_name");
					next unless ($flds[1] =~ m/^\("(.*)"\)$/);
					$syms{$1} = 1;
				}
			}
		}
		elsif (@err == 1)    # Linux and sometimes windows
		{
			my $cmd = "$objdump -Wi $bin 2>/dev/null";
			@dumpout = `$cmd`;    # no run_log because of redirections
			@dumpout = _dump_filter(\@dumpout, 'DW_TAG_typedef', 3);
			foreach (@dumpout)
			{
				@flds = split;
				next unless (1 < @flds);
				next
				  if (($flds[0] ne 'DW_AT_name' && $flds[1] ne 'DW_AT_name')
					|| $flds[-1] =~ /^DW_FORM_str/);
				$syms{ $flds[-1] } = 1;
			}
		}
		elsif (@readelferr > 10)
		{

			# FreeBSD, similar output to Linux
			my $cmd = "readelf -w $bin 2>/dev/null";
			@dumpout = ` $cmd`;    # no run_log due to redirections
			@dumpout = _dump_filter(\@dumpout, 'DW_TAG_typedef', 3);

			foreach (@dumpout)
			{
				@flds = split;
				next unless (1 < @flds);
				next if ($flds[0] ne 'DW_AT_name');
				$syms{ $flds[-1] } = 1;
			}
		}
		else
		{
			# no run_log due to redirections.
			@dumpout = `$objdump --stabs $bin 2>/dev/null`;
			foreach (@dumpout)
			{
				@flds = split;
				next if (@flds < 7);
				next if ($flds[1] ne 'LSYM' || $flds[6] !~ /([^:]+):t/);
				## no critic (RegularExpressions::ProhibitCaptureWithoutTest)
				$syms{$1} = 1;
			}
		}
	}
	my @badsyms = grep { /\s/ } keys %syms;
	push(@badsyms, 'date', 'interval', 'timestamp', 'ANY');
	delete @syms{@badsyms};

	my @goodsyms = sort keys %syms;
	my @foundsyms;

	my %foundwords;

	my $setfound = sub {

		# $_ is the name of the file being examined
		# its directory is our current cwd

		return unless (-f $_ && /^.*\.[chly]\z/);

		my $src = file_contents($_);

		# strip C comments
		# We used to use the recipe in perlfaq6 but there is actually no point.
		# We don't need to keep the quoted string values anyway, and
		# on some platforms the complex regex causes perl to barf and crash.
		$src =~ s{/\*.*?\*/}{}gs;

		foreach my $word (split(/\W+/, $src))
		{
			$foundwords{$word} = 1;
		}
	};

	File::Find::find($setfound, "$branch_root/pgsql");

	foreach my $sym (@goodsyms)
	{
		push(@foundsyms, "$sym\n") if exists $foundwords{$sym};
	}

	writelog('typedefs', \@foundsyms);
	$steps_completed .= " find-typedefs";
	return;
}

# meson setup for all platforms
sub meson_setup
{
	my $env = $PGBuild::conf{config_env};
	$env = {%$env};                      # clone it
	delete $env->{CC} if $using_msvc;    # this can confuse meson in this case
	local %ENV = (%ENV, %$env);
	$ENV{MSYS2_ARG_CONV_EXCL} = "-Dextra";

	my @quoted_opts;
	foreach my $c_opt (@$meson_opts)
	{
		if ($c_opt =~ /['"]/)
		{
			push(@quoted_opts, $c_opt);
		}
		elsif ($using_msvc)
		{
			push(@quoted_opts, qq{"$c_opt"});
		}
		else
		{
			push(@quoted_opts, "'$c_opt'");
		}
	}

	my $docs_opts = "";
	$docs_opts = "-Ddocs=enabled"
	  if defined($PGBuild::conf{optional_steps}->{build_docs});
	$docs_opts .= " -Ddocs_pdf=enabled"
	  if $docs_opts && ($PGBuild::conf{extra_doc_targets} || "") =~ /[.]pdf/;

	my $confstr = join(" ",
		"-Dauto_features=disabled", @quoted_opts, $docs_opts, "-Dlibdir=lib",
		qq{-Dprefix="$installdir"}, "-Dpgport=$buildport");

	my $srcdir = $from_source || 'pgsql';

	# use default ninja backend on all platforms
	my @confout = run_log("meson setup $confstr $pgsql $srcdir");

	my $status = $? >> 8;

	move "$pgsql/meson-logs/meson-log.txt", "$pgsql/meson-logs/setup.log";

	my $log = PGBuild::Log->new("setup");
	foreach my $logfile ("$pgsql/meson-logs/setup.log",
		"$pgsql/src/include/pg_config.h")
	{
		$log->add_log($logfile) if -s $logfile;
	}
	push(@confout, $log->log_string);

	print "======== setup output ===========\n", @confout
	  if ($verbose > 1);

	writelog('configure', \@confout);

	if ($status)
	{
		send_result('Configure', $status, \@confout);
	}
	$steps_completed .= " Configure";

	return;

}

# non-meson MSVC setup
sub msvc_setup
{
	my $lconfig = { %$config_opts, "--with-pgport" => $buildport };
	my $conf = Data::Dumper->Dump([$lconfig], ['config']);
	my @text = (
		"# Configuration arguments for vcbuild.\n",
		"# written by buildfarm client \n",
		"use strict; \n",
		"use warnings;\n",
		"our $conf \n", "1;\n"
	);

	my $handle;
	open($handle, ">", "$pgsql/src/tools/msvc/config.pl")
	  || die "opening $pgsql/src/tools/msvc/config.pl: $!";
	print $handle @text;
	close($handle);

	push(@text, "# no configure step for MSCV - config file shown\n");

	writelog('configure', \@text);

	$steps_completed .= " Configure";
	return;
}

# setup entry, directly implements autoconf setup,
# calls above for meson / msvc
sub configure
{
	if ($using_meson)
	{
		meson_setup();
		return;
	}

	if ($using_msvc)
	{
		msvc_setup();
		return;
	}

	# autoconf/configure setup

	my @quoted_opts;
	foreach my $c_opt (@$config_opts)
	{
		if ($c_opt =~ /['"]/)
		{
			push(@quoted_opts, $c_opt);
		}
		else
		{
			push(@quoted_opts, "'$c_opt'");
		}
	}

	my $confstr = join(" ",
		@quoted_opts, "--prefix=$installdir", "--with-pgport=$buildport");

	my $accachefile;
	if ($use_accache)
	{
		# set up cache directory for autoconf cache
		my $accachedir = "$buildroot/accache-$animal";
		mkpath $accachedir;
		$accachedir = abs_path($accachedir);

		# remove old cache file if configure script is newer
		# in the case of from_source, or has been changed for this run
		# or the run is forced, in the usual build from git case.
		# The same logic also applies to src/template/*
		$accachefile = "$accachedir/config-$branch.cache";
		if (-e $accachefile)
		{
			my $obsolete = 0;
			my @cache_stat = stat $accachefile;
			my $cache_mod = $cache_stat[9];
			if ($from_source)
			{
				foreach my $conf (
					glob(
						"$from_source/configure
                         $from_source/src/template/*"
					)
				  )
				{
					my @tmpstat = stat $conf;
					$obsolete ||= -e $conf && $tmpstat[9] > $cache_mod;
				}
			}
			else
			{
				my $last_stage = get_last_stage() || "";
				$obsolete = grep { /^configure / } @changed_files;
				$obsolete ||= grep { m!^src/template/! } @changed_files;

				# $last_status == 0 means a forced build
				$obsolete ||= $last_status == 0;
				$obsolete ||=
				  $last_stage =~ /^(Make|Configure|Contrib|.*-build)$/;
			}

			# also remove if the buildfarm config file is newer, or the options
			# have been changed via --config_set.
			#
			# we currently don't allow overriding the config file
			# environment settings via --config-set, but if we did
			# we'd have to account for that here too.
			#
			# if the user alters the environment that's set externally
			# for the buildfarm we can't really do anything about that.
			$obsolete ||= grep { /config_opts/ } @config_set;
			$obsolete ||= $buildconf_mod > $cache_mod;

			unlink $accachefile if $obsolete;
		}
		$confstr .= " --cache-file='$accachefile'";
	}

	my $env = $PGBuild::conf{config_env};
	$env = {%$env};    # shallow clone it
	if ($use_valgrind && exists $PGBuild::conf{valgrind_config_env_extra})
	{
		my $vgenv = $PGBuild::conf{valgrind_config_env_extra};
		while (my ($key, $val) = each %$vgenv)
		{
			if (defined $env->{$key})
			{
				$env->{$key} .= " $val";
			}
			else
			{
				$env->{$key} = $val;
			}
		}
	}
	if ($use_discard_caches && $branch ne 'HEAD' && $branch lt 'REL_14')
	{
		if (defined $env->{CPPFLAGS})
		{
			$env->{CPPFLAGS} .= " -DCLOBBER_CACHE_ALWAYS";
		}
		else
		{
			$env->{CPPFLAGS} = "-DCLOBBER_CACHE_ALWAYS";
		}
	}

	my $envstr = "";
	while (my ($key, $val) = each %$env)
	{
		$envstr .= "$key='$val' ";
	}

	my $conf_path =
	  $use_vpath
	  ? ($from_source ? "$from_source/configure" : "../pgsql/configure")
	  : "./configure";

	if ($use_vpath)
	{
		# if you're using a vpath the source must be pristine for configure
		(my $conf_stat = $conf_path) =~ s/configure$/config.status/;
		(my $conf_log = $conf_path) =~ s/configure$/config.log/;

		die "source not config clean" if (-e $conf_stat || -e $conf_log);
	}

	my @confout = run_log("cd $pgsql && $envstr $conf_path $confstr");

	my $status = $? >> 8;

	print "======== configure output ===========\n", @confout
	  if ($verbose > 1);

	if (-s "$pgsql/config.log")
	{
		my $log = PGBuild::Log->new("configure");
		$log->add_log("$pgsql/config.log");
		push(@confout, $log->log_string);
	}

	writelog('configure', \@confout);

	if ($status)
	{
		unlink $accachefile
		  if $use_accache;

		send_result('Configure', $status, \@confout);
	}

	if ($use_vpath && $from_source)
	{
		# vpath construction copies stuff from the source directory including
		# the buildroot stucture if it's there. Clean it up. This is not
		# necessary except in from-source builds because otherwise we would
		# have already checked that the directory was git-clean. This stuff
		# is not harmful but it can be confusing.
		my $bfdir = basename $buildroot;
		rmtree("$pgsql/$bfdir") if -d "$pgsql/$bfdir";
	}

	$steps_completed .= " Configure";
	return;
}

sub archive_report
{
	return unless defined($archive_reports) && $archive_reports > 0;
	my ($report, $stage, $log) = @_;
	my $dest = "$buildroot/archive/$animal/$branch";
	mkpath $dest;
	my ($sec, $min, $hour, $mday, $mon, $year, $wday, $yday, $isdst) =
	  localtime(time);
	my $suffix = sprintf(
		"%.4d%.2d%.2d:%.2d%.2d%.2d",
		$year + 1900,
		$mon + 1, $mday, $hour, $min, $sec
	);

	my $fname = basename $report;
	copy $report, "$dest/$fname.$suffix";

	# On failure, also drop the stage log next to the web-txn so you can
	# still see why the run failed after the next run has rewritten
	# $lrname/. It shares the web-txn's timestamp suffix so the two
	# travel as a pair through pruning below.
	if ($stage && $stage ne 'OK' && $log && @$log)
	{
		(my $safe_stage = $stage) =~ s![/\s]!_!g;
		my $logpath = "$dest/$safe_stage.log.$suffix";
		if (open(my $fh, '>', $logpath))
		{
			print $fh @$log;
			close $fh;
		}
		else
		{
			print "archive_report: opening $logpath: $!\n";
		}
	}

	_prune_archive($dest, $archive_reports);
	return;
}

# Keep the newest $keep web-txn entries; for each older one removed, also
# remove any stage log archived with the same timestamp suffix so a
# web-txn and its failure log age out together.
sub _prune_archive
{
	my ($dir, $keep) = @_;
	my @txn = sort glob("$dir/web-txn.data.*");
	return unless @txn > $keep;
	splice @txn, -$keep;
	for my $t (@txn)
	{
		my ($sfx) = $t =~ /\.(\d{8}:\d{6})$/;
		unlink $t;
		unlink glob("$dir/*.log.$sfx") if defined $sfx;
	}
	return;
}

# a reference to this subroutine is stored in the Utils module and it is called
# everywhere as send_result(...)

sub send_res
{
	my $stage = shift;

	set_last_stage($stage);
	$exit_stage = $stage;

	my $ts = $now || time;
	my $status = shift || 0;
	my $log = shift || [];
	print "======== log passed to send_result ===========\n", @$log
	  if ($verbose > 1)
	  or ($status && $show_error_log);

	# the log should still be in the stage logs and thus in runlogs.tgz.
	# this just stops us from trying to send a huge uncompressed log entry
	# that might make the web server barf.
	my $loglen = 0;
	$loglen += length($_) foreach (@$log);

	# Hold on to the un-truncated log for the on-disk archive below. When
	# no truncation happens $full_log and $log are the same arrayref, so
	# this is just one scalar assignment — O(1) regardless of log size.
	my $full_log = $log;
	$log = ["log too long - see stage log\n"] if $loglen > 20_000_000;

	# stage logs are not sent for these stages
	my $send_stage_logs = $stage !~ /CVS|Git|SCM|Pre-run-port-check/;

	# If the log is exactly what is in a stage log, which the server gets
	# anyway, just name that stage log in the config instead of sending
	# the log again.
	if ($stage ne 'OK' && $send_stage_logs)
	{
		$failed_stage_log = written_log_file($full_log);
		$log = [] if $failed_stage_log;
	}

	unshift(@$log,
		"Last file mtime in snapshot: ",
		scalar(gmtime($current_snap)),
		" GMT\n", "===================================================\n")
	  unless ($from_source || !$current_snap);

	my $log_data = join("", @$log);
	my $confsum = "";
	my $changed_this_run = "";
	my $changed_since_success = "";
	$changed_this_run = join("!", @changed_files)
	  if @changed_files;
	$changed_since_success = join("!", @changed_since_success)
	  if ($stage ne 'OK' && @changed_since_success);

	if ($stage eq 'OK')
	{
		$confsum = $saved_config;
	}
	elsif ($send_stage_logs)
	{
		$confsum = get_config_summary();
	}
	else
	{
		$confsum = get_script_config_dump();
	}

	my $savedata = Data::Dumper->Dump(
		[
			$changed_this_run, $changed_since_success, $branch, $status, $stage,
			$animal, $ts, $log_data, $confsum, $target, $verbose, $secret
		],
		[
			qw(changed_this_run changed_since_success branch status stage
			  animal ts log_data confsum target verbose secret)
		]
	);

	my $lrname = $st_prefix . $logdirname;

	# might happen if there is a CVS failure and have never got further
	mkdir $lrname unless -d $lrname;

	my $txfname = "$lrname/web-txn.data";
	my $txdhandle;
	open($txdhandle, ">", "$txfname") || die "opening $txfname: $!";
	print $txdhandle $savedata;
	close($txdhandle);

	archive_report($txfname, $stage, $full_log);

	if ($nosend || $stage eq 'CVS' || $stage eq 'CVS-status')
	{
		print "Branch: $branch\n";
		if ($stage eq 'OK')
		{
			print "All stages succeeded\n";
			set_last('success.snap', $current_snap) unless $nostatus;
			exit(0);
		}
		else
		{
			print "Stage $stage failed with status $status\n";
			exit(1);
		}
	}

	if ($send_stage_logs)
	{

		chdir($lrname);

		# update lastcommand.log's timestamps to right now if we timed out,
		# so the run time shown is realistic
		utime(undef, undef, "lastcommand.log");
		my @logfiles = glob("*.log");
		my %mtimes = map { my @st = stat $_; $_ => $st[9] } @logfiles;
		@logfiles = sort { $mtimes{$a} <=> $mtimes{$b} } @logfiles;
		my $logfiles = join(' ', @logfiles);
		$tar_log_cmd =~ s/\*\.log/$logfiles/;
		system("$tar_log_cmd 2>&1 ");
		chdir($branch_root);

	}
	else
	{

		# these would be from an earlier run, since we
		# do cleanlogs() after the cvs stage
		# so don't send them.
		unlink "$lrname/runlogs.tgz";
	}

	my $txstatus;

	if ($use_auxpath)
	{

		unless (-x "$aux_path/run_web_txn.pl")
		{
			print "Could not locate $aux_path/run_web_txn.pl\n";
			exit(1);
		}

		$ENV{PERL5LIB} = $aux_path;
		system("$aux_path/run_web_txn.pl $lrname");
		$txstatus = $? >> 8;
	}
	else
	{
		$txstatus = PGBuild::WebTxn::run_web_txn($lrname) ? 0 : 1;

	}

	if ($txstatus)
	{
		print "Web txn failed with status: $txstatus\n";

		# if the web txn fails, restore the timestamps
		# so we try again the next time.
		set_last('status', $last_status) unless $nostatus;
		set_last('run.snap', $last_run_snap) unless $nostatus;
		exit($txstatus);
	}

	unless ($stage eq 'OK' || $quiet)
	{
		print time_str(), "failed at stage $stage\n";
	}

	set_last('success.snap', $current_snap) if ($stage eq 'OK' && !$nostatus);

	exit 0;
}

sub get_config_summary
{
	my $config = "";

	# if configure bugs out there might not be a log file at all
	# in that case just return the rest of the summary.

	unless ($using_msvc || !-e "$pgsql/config.log")
	{
		my @lines = file_lines("$pgsql/config.log");
		my $start = undef;
		foreach (@lines)
		{
			if (!$start && /created by PostgreSQL configure/)
			{
				$start = 1;
				s/It was/This file was/;
			}
			next unless $start;
			last if /Core tests/;
			next if /^\#/;
			next if /= <?unknown>?/;

			# split up long configure line
			if (m!\$.*configure.*--with!)
			{
				foreach my $lpos (70, 140, 210, 280, 350, 420)
				{
					my $pos = index($_, " ", $lpos);
					substr($_, $pos + 1, 0, "\\\n        ") if ($pos > 0);
				}
			}
			$config .= $_;
		}
		$config .=
		  "\n========================================================\n";
	}
	$config .= get_script_config_dump();
	return $config;
}

sub get_script_config_dump
{
	my $conf = {
		%PGBuild::conf,    # shallow copy
		script_version => $VERSION,
		invocation_args => \@invocation_args,
		steps_completed => [ split(/\s+/, $steps_completed) ],
		orig_env => $orig_env,
		bf_perl_version => "$Config{version}",
	};
	delete $conf->{secret};

	# Report locales as the owner wrote it, not as normalize_locales()
	# turned it into for run-time use, and don't report a key the owner
	# never set.
	if ($had_locales_config)
	{
		$conf->{locales} = $orig_locales_config;
	}
	else
	{
		delete $conf->{locales};
	}
	my @modkeys = grep { /^PGBuild/ } keys %INC;
	foreach (@modkeys)
	{
		s!/!::!g;
		s/\.pm$//;
	}
	my %versions;
	foreach my $mod (sort @modkeys)
	{
		## no critic (ProhibitStringyEval)
		my $str = "\$versions{'$mod'} = \$${mod}::VERSION;";
		eval $str;
	}
	$conf->{module_versions} = \%versions;
	$conf->{failed_stage_log} = $failed_stage_log if $failed_stage_log;
	$conf->{skip_steps} = join(" ", keys %skip_steps) if %skip_steps;
	$conf->{only_steps} = join(" ", keys %only_steps) if %only_steps;
	no warnings qw(once);    # silence old perls about following line
	local $Data::Dumper::Sortkeys = 1;
	return Data::Dumper->Dump([$conf], ['Script_Config']);
}

sub scm_timeout
{
	my $wait_time = shift;
	my $who_to_kill = getpgrp(0);
	my $sig = SIGTERM;
	$sig = -$sig;
	print "waiting $wait_time secs to time out process $who_to_kill\n"
	  if $verbose;
	foreach my $sig (qw(INT TERM HUP QUIT))
	{
		$SIG{$sig} = 'DEFAULT';
	}
	sleep($wait_time);
	print STDERR "SCM timeout reached, cannot continue\n";
	$SIG{TERM} = 'IGNORE';    # so we don't kill ourself, we're exiting anyway
							  # kill the whole process group
	unless (kill $sig, $who_to_kill)
	{
		print "scm timeout kill failed\n";
	}
	return 0;
}

sub silent_terminate
{
	exit 0;
}

sub wait_timeout
{
	my $wait_time = shift;
	foreach my $sig (qw(INT HUP QUIT), @usig)
	{
		$SIG{$sig} = 'DEFAULT';
	}
	$SIG{'TERM'} = \&silent_terminate;

	# loop to absorb any unexpected signals without dying early
	my $end_time = time + $wait_time;
	while (time < $end_time)
	{
		my $delay = $end_time - time;
		sleep($delay);
	}
	print STDERR "Run timed out, terminating.\n";
	my $sig = $usig[0] || 'TERM';
	kill $sig, $main_pid;
	return 0;
}
