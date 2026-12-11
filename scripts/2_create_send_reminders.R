#--------------------------------------------------------------------------------------------
# File name: 		      2_create_send_reminders.R
# Creation date:      2022-03-22
# Author:          		César Landín
# Purpose:
# 	- This script defines functions to prepare three type of reminder emails for conferences:
#     1. Reminders to check if future conferences have announced submission deadlines,
#     2. Reminders to send an abstract or paper to a conference,
#     3. Reminders to prepare slides for conferences.
#--------------------------------------------------------------------------------------------

#################### Import packages #################### 
pacman::p_load(this.path, gmailr, tidyverse, lubridate,
               magrittr, readxl, writexl)
options(gargle_oauth_email = TRUE)
source(file.path(this.dir(), "timezone_helpers.R"))
#########################################################

############################################################
##    (1): Define all functions and general parameters.   ##
############################################################
# (1.1): Import parameters as objects. #
root_path <- str_replace(this.dir(), fixed("/scripts"), "")
current_params <- read_excel(file.path(root_path, "data", "rem_parameters.xlsx"))
for (c in colnames(current_params)) {
  assign(c, current_params %>% pull(c))
}

# Time zones to show deadline times in (falls back to this computer's time zone).
display_zones <- parse_display_timezones(if (exists("display_timezones")) display_timezones else NA)
# Reminders for deadlines due before this time are sent one day earlier (zone: this computer's if blank).
cutoff_time <- if (exists("reminder_cutoff_time") && !is.na(reminder_cutoff_time)) reminder_cutoff_time else "17:00"
cutoff_tz <- if (exists("reminder_cutoff_tz")) reminder_cutoff_tz else NA

# (1.2): Authenticate client secret. #
gm_auth_configure(path = secret_path)
gm_auth(email = email_from)

# (1.3): Define current date. #
todays_date <- today()

# (1.4): Define activated reminders. Quit if none activated. #
activated_rems <- "fut_conf"[fut_conf_activate] %>% 
  append("conf_dl"[conf_dl_activate]) %>% 
  append("grant_dl"[grant_dl_activate]) %>% 
  append("up_pres"[up_pres_activate])
if (is_empty(activated_rems)) {quit(save = "no")}

# (1.5): Function that converts "days" to "day" #
clean_days_s <- function(string) {
  ifelse(str_detect(string, "1"), 
         str_replace(string, "s", ""), 
         string)
}

# (1.6): Function that names the reminder sent f days before the deadline ("today", "2 weeks"...). #
# Also used for the notif_ column names (e.g. notif_2weeks).
time_until_label <- function(f) {
  if (f == 0) {
    "today"
  } else if (f >= 1 & f < 7) {
    str_c(f, " days")
  } else if (f >= 7 & f < 29) {
    str_c(round(time_length(days(f), unit = "weeks"), 0), " weeks")
  } else {
    str_c(round(time_length(days(f), unit = "months"), 0), " months")
  }
}

# (1.7): Function that checks variable exists AND is not NA. #
exists_not_na <- function(string) {
  if (exists(string)) {
    !is.na(eval(as.name(string))) & eval(as.name(string)) != "NA"
  } else {
    FALSE
  }
}   

#########################################################
##    (2): Loop over reminder types and conferences.   ##
#########################################################
# (2.1): Loop over reminder types. #
now()
for (rem_type in activated_rems) {
  
  # Import reminder file.
  rem_file <- case_when(rem_type == "fut_conf" ~ "rem_future_conferences.xlsx",
                        rem_type == "conf_dl" ~ "rem_conference_deadlines.xlsx",
                        rem_type == "grant_dl" ~ "rem_grant_deadlines.xlsx",
                        rem_type == "up_pres" ~ "rem_upcoming_presentations.xlsx")
  current_dataset <- read_excel(file.path(root_path, "data", rem_file))
  if (nrow(current_dataset) == 0) next
  # Keep the deadline as typed, to write it back unchanged if it can't be read as a date.
  current_dataset %<>% 
    mutate(deadline_typed = as.character(deadline),
           deadline = ymd(deadline, quiet = TRUE)) %>% 
    arrange(deadline)
  # Store deadline times as "HH:MM" text, whatever format they were typed in.
  if ("deadline_time" %in% colnames(current_dataset)) {
    current_dataset %<>% mutate(deadline_time = normalize_time_column(deadline_time))
  }
  
  # Define comma separated emails to send reminders.
  current_emails <- eval(as.name(str_c(rem_type, "_emails")))
  
  # Define reminder frequencies.
  current_freq <- eval(as.name(str_c(rem_type, "_freq"))) %>% 
    str_split(",") %>% 
    unlist() %>% 
    as.numeric()
  
  # Add a notif_ column for every reminder frequency not tracked yet (NA = not sent yet), so a
  # new spreadsheet works and every frequency counts toward marking the deadline complete.
  freq_cols <- unique(str_c("notif_", str_replace(map_chr(current_freq, time_until_label), " ", "")))
  for (freq_col in freq_cols) {
    if (!freq_col %in% colnames(current_dataset)) current_dataset[[freq_col]] <- NA_real_
  }
  
  # Empty dataframe to fill out with results.
  current_results <- tibble()
  
  # Loop over conferences / presentations.
  for (row in 1:nrow(current_dataset)) {
    
    # Assign dataset variables as objects in environment.
    for (c in colnames(current_dataset)) {
      assign(c, current_dataset[row,] %>% pull(c))
    }
    
    # Define current dataset variable names.
    current_varnames <- colnames(current_dataset)
    
    # Check if reminders need to be sent if not marked as complete.
    complete <- ifelse(is.na(complete), FALSE, complete)
    if (complete == 0 && is.na(deadline)) {
      # Without a deadline there is nothing to schedule. Skip the row so the others still get sent.
      print(paste0("Skipped row in ", rem_file, " (blank or unreadable deadline): ", deadline_typed, " ", description))
    } else if (complete == 0) {
      
      # When to send reminders. With a deadline time, schedule from the due date in cutoff_tz
      # (one day earlier if due before cutoff_time); otherwise from the deadline date as before.
      if (rem_type == "conf_dl" && exists_not_na("deadline_time")) {
        schedule <- reminder_schedule(deadline, deadline_time, ifelse(exists_not_na("timezone"), timezone, NA),
                                      cutoff_time, cutoff_tz)
      } else {
        schedule <- list(reminder_date = deadline, due_date = deadline, due_label = NA_character_)
      }
      reminder_date <- schedule$reminder_date
      
      # Loop over reminder frequencies.
      sent_email <- 0
      for (f in current_freq) {
        
        # Define time until deadline and reminder title.
        dead_type <- ifelse(exists_not_na("dead_type"), dead_type, "")
        # Presentation reminder kind, matched by keyword so both "slide submission" and
        # "Reminder to submit slides" work: slides, paper, or a general presentation reminder.
        pres_kind <- case_when(str_detect(str_to_lower(dead_type), "slide") ~ "slides",
                               str_detect(str_to_lower(dead_type), "paper") ~ "paper",
                               TRUE ~ "presentation")
        # Grant reminder kind: dead_type in lower case without a trailing " reminder", so
        # "deliverable", "Deliverable reminder" and other types like "report" all work.
        grant_kind <- str_trim(str_remove(str_to_lower(dead_type), " reminder$"))
        grant_kind <- ifelse(grant_kind == "", "submission", grant_kind)
        # Conference submission kind: abstract, paper, or dead_type in lower case (blank if not given).
        conf_kind <- str_trim(str_to_lower(dead_type))
        conf_kind <- case_when(str_detect(conf_kind, "abstract") ~ "abstract",
                               str_detect(conf_kind, "paper") ~ "paper",
                               TRUE ~ conf_kind)
        rem_description <- case_when(rem_type == "fut_conf" ~ "predicted deadline",
                                     rem_type == "conf_dl" ~ str_squish(paste(conf_kind, "submission deadline")),
                                     rem_type == "grant_dl" ~ paste("grant", grant_kind, "deadline"),
                                     rem_type == "up_pres" ~ 
                                       case_when(pres_kind == "presentation" ~ "conference presentation",
                                                 pres_kind == "paper" ~ "conference paper submission deadline",
                                                 pres_kind == "slides" ~ "conference slide submission deadline"))
        
        # Define email titles.
        time_until_deadline <- time_until_label(f)
        if (!is.na(schedule$due_label)) {
          # Deadline with a time: word the title by the real days left until the due date.
          days_left <- as.numeric(schedule$due_date - todays_date)
          when_due <- case_when(days_left <= 0 ~ "TODAY", days_left == 1 ~ "TOMORROW",
                                TRUE ~ str_c("IN ", days_left, " DAYS"))
          if (f == 0) {
            rem_title <- str_c("FINAL REMINDER - ", str_to_upper(rem_description), " ", when_due)
          } else if (days_left < 7) {
            rem_title <- str_c(str_to_upper(rem_description), " ", when_due)
          } else {
            rem_title <- paste("Upcoming", rem_description)
          }
        } else if (f == 0) {
          rem_title <- str_c("FINAL REMINDER - ", str_to_upper(rem_description), " TODAY")
        } else if (f >= 1 & f < 7) {
          rem_title <- str_c(str_to_upper(rem_description), " IN ", str_to_upper(clean_days_s(time_until_deadline)))
        } else {
          rem_title <- paste("Upcoming", rem_description)
        }
        
        # Future conference reminders have same format independent of time to conference.
        rem_title <- ifelse(rem_type == "fut_conf", "Upcoming predicted conference deadline", rem_title)
        
        # Paste full email title.
        rem_title <- str_c(proj_name, " //// ", rem_title, ": ",
                           ifelse(is.na(schedule$due_label), as.character(deadline),
                                  str_c(as.character(schedule$due_date), " ", schedule$due_label)))
        
        # Check if reminder exists / has been sent. If doesn't exist, it hasn't been sent.
        notif_varname <- str_c("notif_", str_replace(time_until_deadline, " ", ""))
        rem_sent <- ifelse(eval(as.name(notif_varname)) %in% c(0, NA), 0, 1)
        
        # Send reminders depending on dates and reminder status.
        if (!rem_sent & # (1) reminder not sent yet, 
            sent_email == 0 & # (2) an email for same conference / presentation hasn't been sent in current run, and
            (reminder_date - todays_date) >= 0 & (reminder_date - todays_date) <= f) { # (3) within timeframe to send reminder
          
          # Assign reminder variable and add to list of variables to export.
          assign(notif_varname, 1)
          
          # Define reminder text.
          if (rem_type == "fut_conf") {
            # FUTURE CONFERENCE REMINDERS
            rem_text <- str_c("<html><body>",
                              "Hello, <br><br>",
                              "This is an automated reminder that the ", description, " is predicted to take place on ", deadline, ". <br><br>",
                              ifelse(exists_not_na("website"),
                                     str_c("Please remember to check the website for up to date conference information: ", website, " <br><br>"),
                                     "Please remember to check for up to date conference information. <br><br>"),
                              "Best, <br><br>",
                              name_from,
                              "</body></html>")
          } else if (rem_type == "conf_dl") {
            # CONFERENCE DEADLINE REMINDERS
            # Deadline time converted to the display time zones (empty if no time given).
            time_html <- ifelse(exists_not_na("deadline_time"),
                                deadline_time_html(deadline, deadline_time,
                                                   ifelse(exists_not_na("timezone"), timezone, NA),
                                                   display_zones),
                                "")
            rem_text <- str_c("<html><body>",
                              "Hello, <br><br>",
                              "This is an automated reminder that the ",
                              ifelse(exists_not_na("description"), description, "conference"), " has ",
                              ifelse(str_detect(conf_kind, "^[aeiou]"), "an ", "a "),
                              str_squish(paste(conf_kind, "submission deadline")),
                              " coming up on ", deadline, ". <br><br>",
                              time_html,
                              "Please remember to submit", ifelse(conf_kind == "", "", str_c(" the ", conf_kind)),
                              ifelse(exists_not_na("submission"), str_c(" to ", submission), ""),
                              " as soon as possible. <br><br>",
                              ifelse(exists_not_na("website"), str_c("For more information, please refer to ", website, ". <br><br>"), ""),
                              ifelse(exists_not_na("questions"), str_c("For any questions, please contact ", questions, ". <br><br>"), ""),
                              "Best, <br><br>",
                              name_from,
                              "</body></html>")
          } else if (rem_type == "up_pres") {
            rem_text <- str_c("<html><body>",
                              "Hello, <br><br>",
                              "This is an automated reminder that the ", description, " is going to take place soon. <br><br>",
                              ifelse(pres_kind == "presentation",
                                     "No further action is needed at this time. <br><br>",
                                     str_c("Please remember to submit the ", pres_kind,
                                           ifelse(exists_not_na("submission"), str_c(" to ", submission), ""),
                                           " as soon as possible. <br><br>")),
                              ifelse(exists_not_na("website"), str_c("For more information, please refer to ", website, ". <br><br>"), ""),
                              "Best, <br><br>",
                              name_from,
                              "</body></html>")
            
          } else if (rem_type == "grant_dl") {
            rem_text <- str_c("<html><body>",
                              "Hello, <br><br>",
                              "This is an automated reminder that the ", description,  " has ",
                              ifelse(str_detect(grant_kind, "^[aeiou]"), "an ", "a "), grant_kind,
                              ifelse(grant_kind == "submission", "", " submission"),
                              " deadline coming up on ", deadline, ". <br><br>",
                              ifelse(exists_not_na("details") && details != "",
                                     str_c("This grant requires the following: <br><br>", details, "<br><br>"), ""),
                              "Please remember to submit", ifelse(grant_kind == "submission", "", str_c(" the ", grant_kind)),
                              ifelse(exists_not_na("submission"), str_c(" to ", submission), ""),
                              " as soon as possible. <br><br>",
                              ifelse(exists_not_na("questions"), str_c("For any questions, please contact ", questions, ". <br><br>"), ""),
                              "Best, <br><br>",
                              name_from,
                              "</body></html>")
          }
          
          # Prepare and send email.
          email_body <-
            gm_mime() %>%
            gm_to(current_emails) %>%  
            gm_from(email_from) %>%
            gm_subject(rem_title) %>%
            gm_html_body(rem_text)
          gm_send_message(email_body)
          
          # Flag email sent.
          print(paste(rem_type, "email sent"))
          sent_email <- 1
          
          # Alternative: reminder hasn't been sent but deadline still in future -> sent reminder as 0.
        } else if (!rem_sent & (reminder_date - todays_date) > f) {
          assign(notif_varname, 0)
        }
      }
    }
    
    # Append notification variables to list of current variable names.
    current_varnames <- c(current_varnames, ls()[str_detect(ls(), "notif") & !str_detect(ls(), "varname")]) %>% unique()
    
    # Save current parameters in dataframe.
    temp_row <- mget(current_varnames) %>% 
      as_tibble()
    current_results %<>% bind_rows(temp_row)
    rm(temp_row, list = current_varnames)
  }
  
  # Save updated Excel. A deadline is complete once all of the current reminders are sent: columns
  # left over from frequencies no longer used don't count, and neither do rows without a deadline.
  current_results %<>%
    mutate(across(starts_with("notif_"), ~ifelse(is.na(.) & !is.na(deadline), 1, .)),
           complete = ifelse(!is.na(deadline) & rowSums(across(all_of(freq_cols))) == length(freq_cols), 1, complete),
           deadline = coalesce(str_replace_all(deadline, "-", "_"), deadline_typed)) %>% 
    select(-deadline_typed)
  write_xlsx(current_results, file.path(root_path, "data", rem_file))
}

