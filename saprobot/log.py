import logging
from logging.handlers import TimedRotatingFileHandler
import os

LOG_DIR = r"C:\saprobot\logs"
os.makedirs(LOG_DIR, exist_ok=True)

LOG_FILE_BASE = os.path.join(LOG_DIR, "sorompo_log")

logger = logging.getLogger("sorompo_logger")
logger.setLevel(logging.DEBUG)

log_handler = TimedRotatingFileHandler(
    filename=LOG_FILE_BASE,
    when="midnight",
    interval=1,
    backupCount=7,
    encoding="utf-8",
    utc=False
)
log_handler.suffix = "%Y-%m-%d.log"

formatter = logging.Formatter('[%(asctime)s] %(levelname)s: %(message)s')
log_handler.setFormatter(formatter)

console_handler = logging.StreamHandler()
console_handler.setFormatter(formatter)

if not logger.hasHandlers():
    logger.addHandler(log_handler)
    logger.addHandler(console_handler)