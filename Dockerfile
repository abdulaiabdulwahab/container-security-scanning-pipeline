# Use an actively maintained, relatively small base image.
FROM python:3.15-slim-bookworm

# Reduce unnecessary Python-generated files.
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

# Set the working directory.
WORKDIR /app

# Copy only the application code.
COPY app/server.py /app/server.py

# Run as a non-root user.
USER 10001:10001

# Application listens on port 8080.
EXPOSE 8080

# Start the application.
CMD ["python", "/app/server.py"]
